/*-
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Test-only module (not part of any patch): build a nonlinear skb (a
 * linear part plus one page fragment), call skb_linearize() and check the
 * result, with the fragment at offset 0 and at offset FRAGOFF in its page.
 * Sizes keep the fragment smaller than the tailroom, so the unfixed
 * skb_copy() corrupts the data without writing past its buffer.
 *
 * kldload ./lkpi_skb_linearize_test.ko; the verdict goes to the console.
 */

#include <sys/param.h>
#include <sys/kernel.h>
#include <sys/module.h>

#include <linux/gfp.h>
#include <linux/mm.h>
#include <linux/skbuff.h>

#define	HEADROOM	64
#define	HEADLEN		100
#define	FRAGLEN		200
#define	FRAGOFF		512

static int
lkpi_skb_linearize_test(int fragoff)
{
	struct sk_buff *skb;
	struct page *page;
	uint8_t head[HEADLEN], *frag, *d;
	int bad, i, error;

	skb = alloc_skb(4096, GFP_KERNEL);
	if (skb == NULL)
		return (ENOMEM);
	page = alloc_page(GFP_KERNEL);
	if (page == NULL) {
		kfree_skb(skb);
		return (ENOMEM);
	}
	for (i = 0; i < HEADLEN; i++)
		head[i] = 0xa0 + (i % 16);
	frag = (uint8_t *)page_address(page) + fragoff;
	for (i = 0; i < FRAGLEN; i++)
		frag[i] = 0x10 + (i % 16);

	skb_reserve(skb, HEADROOM);
	skb_put_data(skb, head, HEADLEN);
	skb_add_rx_frag(skb, 0, page, fragoff, FRAGLEN, PAGE_SIZE);
	printf("%s: frag offset %d: before: len %u data_len %u nr_frags %u\n",
	    __func__, fragoff, skb->len, skb->data_len, skb_shinfo(skb)->nr_frags);

	error = skb_linearize(skb);
	if (error != 0) {
		printf("%s: skb_linearize() returned %d\n", __func__, error);
		kfree_skb(skb);
		return (EIO);
	}

	d = skb->data;
	bad = 0;
	for (i = 0; i < HEADLEN; i++)
		if (d[i] != head[i])
			bad++;
	for (i = 0; i < FRAGLEN && HEADLEN + i < (int)skb->len; i++)
		if (d[HEADLEN + i] != 0x10 + (i % 16))
			bad++;
	printf("%s: after: len %u (want %u) data_len %u nr_frags %u, "
	    "%d bytes differ\n", __func__, skb->len, HEADLEN + FRAGLEN,
	    skb->data_len, skb_shinfo(skb)->nr_frags, bad);
	error = (skb->len == HEADLEN + FRAGLEN && skb->data_len == 0 &&
	    bad == 0) ? 0 : EIO;
	printf("%s: %s\n", __func__, error == 0 ? "PASS" : "FAIL");
	kfree_skb(skb);
	return (error);
}

static int
lkpi_skb_linearize_test_modevent(module_t mod, int type, void *data)
{

	switch (type) {
	case MOD_LOAD:
		/* Report through the console; always load so unload works. */
		(void)lkpi_skb_linearize_test(0);
		(void)lkpi_skb_linearize_test(FRAGOFF);
		return (0);
	case MOD_UNLOAD:
		return (0);
	default:
		return (EOPNOTSUPP);
	}
}

static moduledata_t lkpi_skb_linearize_test_mod = {
	"lkpi_skb_linearize_test",
	lkpi_skb_linearize_test_modevent,
	NULL
};
DECLARE_MODULE(lkpi_skb_linearize_test, lkpi_skb_linearize_test_mod,
    SI_SUB_DRIVERS, SI_ORDER_ANY);
MODULE_DEPEND(lkpi_skb_linearize_test, linuxkpi, 1, 1, 1);
