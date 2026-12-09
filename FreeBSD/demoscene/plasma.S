/*
 * plasma: freestanding FreeBSD/amd64 intro, no libc, no libdrm.
 *
 * Video: picks the first connected connector and its first (preferred)
 * mode, creates two 32 bpp dumb buffers, mmaps them and sets one on the
 * CRTC. Each frame is drawn into the hidden buffer, then shown with a
 * page flip that the kernel performs at the next vertical blank (vsync).
 *
 * Audio: a forked child process synthesizes a chiptune (square-wave
 * arpeggio and bass, sine kick drum) and streams it to OSS /dev/dsp.
 *
 * Timeline: plasma + bouncing orb until T_CUT, then a tunnel opens from
 * the centre (iris) over one bar and takes the whole screen, flashing on
 * each bar and fading to black at the end. A sine scroller with the
 * greetings runs on top of everything.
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
#define DURATION_MS	(18 * BAR_MS)	/* 33.75 s */
#define T_CUT		(12 * BAR_MS)	/* plasma => tunnel */
#define T_IRIS		BAR_MS		/* iris opening time */
#define FADE_MS		1000		/* fade to black at the end */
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
#define DUMP_DT		117		/* test build: ms between frames */
#ifndef DUMP_T0
#define DUMP_T0		0		/* test build: time of the first one */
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
	 * Test build: render DUMP_N frames at 1280x720 into memory, every
	 * DUMP_DT ms, and write them as raw BGRX pixels to a file.
	 */
	movl	$1280, width(%rip)
	movl	$720, height(%rip)
	movl	$(1280 * 4), dumb+drm_mode_create_dumb_pitch(%rip)
	lea	fbuf(%rip), %rax
	mov	%rax, dst(%rip)
	lea	framefile(%rip), %rdi
	mov	$(O_WRONLY | O_CREAT | O_TRUNC), %esi
	mov	$0644, %edx
	mov	$SYS_open, %eax
	try	1
	mov	%eax, fd(%rip)
	call	mktunnel
	xor	%r14d, %r14d
dumploop:
	imul	$DUMP_DT, %r14d, %eax
	add	$DUMP_T0, %eax
	mov	%eax, t(%rip)
	push	%r14
	call	scene
	pop	%r14
	mov	fd(%rip), %edi
	lea	fbuf(%rip), %rsi
	mov	$(1280 * 720 * 4), %edx
	mov	$SYS_write, %eax
	try	2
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
 * One frame of the demo at time t (ms) into the buffer at dst: plasma and
 * orb before the cut, both plus the opening tunnel during the iris, then
 * the tunnel alone. The scroller is drawn last, on top.
 */
scene:
	cmpl	$(T_CUT + T_IRIS), t(%rip)
	jae	1f
	call	render
	call	orb
	cmpl	$T_CUT, t(%rip)
	jb	2f
1:	call	tunnel
2:	jmp	scroll				/* tail call: scroll returns */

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
	mov	height(%rip), %eax		/* scl = max(1, height / 360) */
	xor	%edx, %edx
	mov	$360, %ecx
	div	%ecx
	test	%eax, %eax
	jnz	1f
	inc	%eax
1:	mov	%eax, scl(%rip)

	lea	sintab(%rip), %rsi		/* rowcol[r]: R = 255, G = B = */
	lea	rowcol(%rip), %rdi		/* S[8r - t/4] */
	xor	%ecx, %ecx
2:	mov	t(%rip), %eax
	shr	$2, %eax
	neg	%eax
	lea	(%rax,%rcx,8), %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	mov	%eax, %edx
	shl	$8, %edx
	or	%edx, %eax
	or	$0xff0000, %eax
	mov	%eax, (%rdi,%rcx,4)
	inc	%ecx
	cmp	$32, %ecx
	jb	2b

	mov	t(%rip), %eax			/* sxoff = t * scl / 6 - width: */
	imul	scl(%rip), %eax			/* the text starts off-screen */
	xor	%edx, %edx			/* on the right */
	mov	$6, %ecx
	div	%ecx
	sub	width(%rip), %eax
	mov	%eax, sxoff(%rip)
	mov	height(%rip), %eax		/* ybase = height / 5 */
	xor	%edx, %edx
	mov	$5, %ecx
	div	%ecx
	mov	%eax, ybase(%rip)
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
	cmp	$textlen, %eax
	jae	sdone				/* past the end of the text */
	mov	%eax, %r12d
	mov	%edx, %eax			/* glyph column = rest / scl */
	xor	%edx, %edx
	divl	scl(%rip)
	mov	$15, %r11d			/* its bit: 15 = leftmost */
	sub	%eax, %r11d
	lea	text(%rip), %r9			/* r9 = glyph of the character */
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
 * shmap[shade] adds the per-frame brightness changes: a flash on each
 * bar (to white on the first one) and the final fade to black.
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
	mov	t(%rip), %eax			/* fade: up to -33 shades */
	sub	$(DURATION_MS - FADE_MS), %eax
	jle	4f
	imul	$33, %eax
	xor	%edx, %edx
	mov	$FADE_MS, %ecx
	div	%ecx
	sub	%eax, %ebp
4:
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
 * Child process: techno synthesizer. Never returns.
 *
 * The song is 4 bars of 16 steps over Am F C G at 128 BPM. A beat is
 * 4 steps; the position in the beat (step % 4) picks the instruments:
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

	xor	%r13d, %r13d			/* step number */
	xor	%r14d, %r14d			/* lead phase */
	xor	%r15d, %r15d			/* bass phase */
mstep:
	cmp	$NSTEPS, %r13d
	jae	mdone
	lea	sintab(%rip), %rsi		/* write() below reuses rsi */
	mov	%r13d, %eax			/* rbx = chords[bar % 4] */
	shr	$4, %eax
	and	$3, %eax
	shl	$4, %eax
	lea	chords(%rip), %rbx
	add	%rax, %rbx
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

	add	%r8d, %r14d			/* lead: +/- ecx/4 */
	mov	%r14d, %edx
	sar	$31, %edx			/* 0 or -1 from the top bit */
	mov	%ecx, %eax
	shr	$2, %eax
	xor	%edx, %eax
	sub	%edx, %eax			/* negate when edx = -1 */
	add	%eax, %ebx

	cmp	$2, %ebp			/* hat: off-beat only */
	jne	mmix
	mov	%ecx, %eax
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
	mov	%bx, (%rdi)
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
dumpfile: .asciz "plasma-audio.raw"
#endif
#ifdef DUMP_FRAMES
framefile: .asciz "plasma-frames.raw"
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
	.p2align 3
d_32:	.double	32
d_96:	.double	96

/* Scroller text: ASCII 32..95 only (upper case), see font. */
text:	.ascii	"GREETINGS FROM FREEBSD!    100% X86-64 ASSEMBLY, NO LIBC, "
	.ascii	"NO LIBDRM, JUST SYSCALLS...    HELLO TO THE CORE TEAM, ALL "
	.ascii	"SRC, PORTS AND DOC COMMITTERS, THE FREEBSD FOUNDATION, "
	.ascii	"BEASTIE, AND OUR FRIENDS AT OPENBSD, NETBSD AND "
	.ascii	"DRAGONFLY...    THE POWER TO SERVE!"
	.set	textlen, . - text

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
#ifdef DUMP_FRAMES
fbuf:	.space	1280 * 720 * 4
#endif
