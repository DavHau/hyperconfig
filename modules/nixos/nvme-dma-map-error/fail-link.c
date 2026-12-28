// For ./test.nix: makes the next `count` calls of dma_iova_link() fail with
// -ENOMEM, as when the IOMMU gets no page for its table. som's kernel has no
// fault injection, so a kprobe skips the function.
#include <linux/kprobes.h>
#include <linux/module.h>

static atomic_t count = ATOMIC_INIT(0);
static atomic_t failed = ATOMIC_INIT(0);
module_param_named(count, count.counter, int, 0644);
module_param_named(failed, failed.counter, int, 0444);

void fail_link_return(void);
asm(".pushsection .text\n"
    ".type fail_link_return, @function\n"
    "fail_link_return:\n"
    ASM_ENDBR
    ASM_RET
    ".size fail_link_return, .-fail_link_return\n"
    ".popsection\n");

static int before(struct kprobe *p, struct pt_regs *regs)
{
	if (atomic_dec_if_positive(&count) < 0)
		return 0;
	atomic_inc(&failed);
	regs->ax = -ENOMEM;
	regs->ip = (unsigned long)fail_link_return;
	return 1;
}

/* Without one the kernel ignores the changed ip (see kernel/fail_function.c). */
static void after(struct kprobe *p, struct pt_regs *regs, unsigned long flags)
{
}

static struct kprobe probe = {
	.symbol_name = "dma_iova_link",
	.pre_handler = before,
	.post_handler = after,
};

static int __init start(void)
{
	return register_kprobe(&probe);
}

static void __exit stop(void)
{
	unregister_kprobe(&probe);
}

module_init(start);
module_exit(stop);
MODULE_DESCRIPTION("Fail dma_iova_link()");
MODULE_LICENSE("GPL");
