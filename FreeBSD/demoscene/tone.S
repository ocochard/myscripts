/*
 * tone: freestanding FreeBSD/amd64 proof of concept for a demoscene intro.
 * No libc: raw syscalls only. Plays a square-wave arpeggio through OSS.
 *
 * FreeBSD syscall ABI: number in rax, args in rdi rsi rdx r10 r8 r9,
 * on return rcx/r11/r8/r9/r10 are clobbered and rdx holds a 2nd result,
 * error => carry flag set, errno in rax.
 */
#include <sys/syscall.h>

/* From <sys/soundcard.h> (not assembler-safe, so values are copied). */
#define SNDCTL_DSP_SPEED	0xc0045002
#define SNDCTL_DSP_SETFMT	0xc0045005
#define SNDCTL_DSP_CHANNELS	0xc0045006
#define AFMT_S16_LE		0x10
#define O_WRONLY		1

#define RATE		48000
#define NOTE_LEN	6000		/* samples per note (125 ms) */
#define NNOTES		6
#define REPEAT		4
#define BUF_BYTES	(NNOTES * NOTE_LEN * 2)

	.text
	.globl	_start
_start:
	/* fd = open("/dev/dsp", O_WRONLY) */
	lea	dsp(%rip), %rdi
	mov	$O_WRONLY, %esi
	mov	$SYS_open, %eax
	syscall
	jc	fail
	mov	%rax, %r12

	/* Format, channels, rate: each ioctl takes a pointer to an int. */
	mov	%r12, %rdi
	mov	$SNDCTL_DSP_SETFMT, %esi
	lea	fmt(%rip), %rdx
	mov	$SYS_ioctl, %eax
	syscall
	jc	fail

	mov	%r12, %rdi
	mov	$SNDCTL_DSP_CHANNELS, %esi
	lea	chans(%rip), %rdx
	mov	$SYS_ioctl, %eax
	syscall
	jc	fail

	mov	%r12, %rdi
	mov	$SNDCTL_DSP_SPEED, %esi
	lea	rate(%rip), %rdx
	mov	$SYS_ioctl, %eax
	syscall
	jc	fail

	/*
	 * Synthesize: for each note, a square wave whose half period (in
	 * samples) comes from the table, with a linear decay envelope.
	 */
	lea	buf(%rip), %rdi
	lea	notes(%rip), %rsi
	mov	$NNOTES, %r8d
note:
	movzbl	(%rsi), %ebx		/* half period */
	inc	%rsi
	mov	%ebx, %r10d		/* countdown to next edge */
	mov	$NOTE_LEN, %r9d		/* remaining samples = amplitude */
	xor	%edx, %edx		/* 0 => +amp, -1 => -amp */
sample:
	mov	%r9d, %eax
	xor	%edx, %eax
	sub	%edx, %eax
	mov	%ax, (%rdi)
	add	$2, %rdi
	dec	%r10d
	jnz	1f
	mov	%ebx, %r10d
	not	%edx
1:	dec	%r9d
	jnz	sample
	dec	%r8d
	jnz	note

	/* Play the buffer REPEAT times, handling short writes. */
	mov	$REPEAT, %r13d
play:
	lea	buf(%rip), %r14
	mov	$BUF_BYTES, %r15d
wloop:
	mov	%r12, %rdi
	mov	%r14, %rsi
	mov	%r15, %rdx
	mov	$SYS_write, %eax
	syscall
	jc	fail
	add	%rax, %r14
	sub	%rax, %r15
	jnz	wloop
	dec	%r13d
	jnz	play

	xor	%edi, %edi		/* exit(0); close on exit drains OSS */
	jmp	quit
fail:
	mov	$1, %edi
quit:
	mov	$SYS_exit, %eax
	syscall

	.section .rodata
dsp:	.asciz	"/dev/dsp"
/* Half periods at 48 kHz: A4 C#5 E5 A5 E5 C#5 */
notes:	.byte	55, 43, 36, 27, 36, 43

	.data
fmt:	.long	AFMT_S16_LE
chans:	.long	1
rate:	.long	RATE

	.bss
	.p2align 4
buf:	.space	BUF_BYTES
