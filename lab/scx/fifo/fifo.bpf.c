// Minimal sched_ext scheduler for the xsprof lab kernel.
//
// One global FIFO dispatch queue: every task is inserted into the built-in
// global DSQ and dispatched from it. Its purpose is to exercise the lab's
// sched_ext lifecycle end to end, not to be a good scheduler.
//
// Built with the *lab kernel's own* libbpf headers and BTF, because a
// struct_ops map must match the target kernel's sched_ext_ops layout exactly;
// a scheduler built against a different kernel fails to load with EINVAL.
#include "vmlinux.h"
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>

#define SCX_SLICE_DFL (20ULL * 1000000ULL)
/* An ops-owned DSQ id: anything below 2^63 that is not a builtin id. */
#define XSPROF_DSQ_ID 0ULL

/* From tools/sched_ext/include/scx/common.bpf.h of the lab kernel tree.
 * Defined here rather than included so the file depends only on libbpf. */
#define BPF_STRUCT_OPS(name, args...) SEC("struct_ops/" #name) BPF_PROG(name, ##args)
#define BPF_STRUCT_OPS_SLEEPABLE(name, args...) SEC("struct_ops.s/" #name) BPF_PROG(name, ##args)

extern void scx_bpf_dsq_insert(struct task_struct *p, u64 dsq_id, u64 slice,
			       u64 enq_flags) __ksym;
extern bool scx_bpf_dsq_move_to_local(u64 dsq_id) __ksym;
extern s32 scx_bpf_create_dsq(u64 dsq_id, s32 node) __ksym;

s32 BPF_STRUCT_OPS(xsprof_fifo_enqueue, struct task_struct *p, u64 enq_flags)
{
	scx_bpf_dsq_insert(p, XSPROF_DSQ_ID, SCX_SLICE_DFL, enq_flags);
	return 0;
}

s32 BPF_STRUCT_OPS(xsprof_fifo_dispatch, s32 cpu, struct task_struct *prev)
{
	(void)cpu;
	(void)prev;
	/* Bounded, unrolled drain: the verifier rejects an unbounded back edge
	 * around a helper call. */
#pragma unroll
	for (int i = 0; i < 16; i++) {
		if (!scx_bpf_dsq_move_to_local(XSPROF_DSQ_ID))
			break;
	}
	return 0;
}

/* sched_ext calls this to finish enabling; without it the scheduler attaches
 * but never leaves the disabled state. */
s32 BPF_STRUCT_OPS_SLEEPABLE(xsprof_fifo_init)
{
	/* The global builtin DSQ is not valid for move_to_local, so the
	 * scheduler creates and drains its own. */
	return scx_bpf_create_dsq(XSPROF_DSQ_ID, -1);
}

SEC(".struct_ops")
struct sched_ext_ops xsprof_fifo_ops = {
	.init = (void *)xsprof_fifo_init,
	.enqueue = (void *)xsprof_fifo_enqueue,
	.dispatch = (void *)xsprof_fifo_dispatch,
	.name = "xsprof_fifo",
};

char _license[] SEC("license") = "GPL";
