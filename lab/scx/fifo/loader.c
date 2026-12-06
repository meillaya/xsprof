// xsprof sched_ext loader: attach the embedded scheduler and stay resident.
//
// The BPF object is embedded so the lab can stage one self-contained binary as
// the arm's scheduler_artifact. The process attaches the struct_ops map and
// then sleeps until SIGTERM/SIGINT; the guest script stops it after the
// workload and xsprof verifies /sys/kernel/sched_ext afterwards.
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <bpf/libbpf.h>
#include <bpf/bpf.h>

#include "fifo_obj.h"

static volatile sig_atomic_t stop;

static void on_signal(int sig)
{
	(void)sig;
	stop = 1;
}

static int quiet(enum libbpf_print_level level, const char *fmt, va_list args)
{
	if (level == LIBBPF_DEBUG)
		return 0;
	return vfprintf(stderr, fmt, args);
}

int main(void)
{
	struct bpf_object *obj = NULL;
	struct bpf_link *link = NULL;
	struct bpf_map *map;
	int rc = 1;

	signal(SIGTERM, on_signal);
	signal(SIGINT, on_signal);
	libbpf_set_print(quiet);

	obj = bpf_object__open_mem(fifo_bpf_o, fifo_bpf_o_len, NULL);
	if (!obj) {
		fprintf(stderr, "xsprof-fifo: cannot open the embedded BPF object: %s\n", strerror(errno));
		return 1;
	}
	if (bpf_object__load(obj)) {
		fprintf(stderr, "xsprof-fifo: cannot load the BPF object: %s\n", strerror(errno));
		goto out;
	}

	bpf_object__for_each_map(map, obj) {
		if (bpf_map__type(map) != BPF_MAP_TYPE_STRUCT_OPS)
			continue;
		link = bpf_map__attach_struct_ops(map);
		if (!link) {
			fprintf(stderr, "xsprof-fifo: cannot attach struct_ops: %s\n", strerror(errno));
			goto out;
		}
		rc = 0;
	}
	if (rc != 0) {
		fprintf(stderr, "xsprof-fifo: the object carries no struct_ops map\n");
		goto out;
	}

	printf("xsprof-fifo: xsprof_fifo attached\n");
	fflush(stdout);
	while (!stop)
		pause();

out:
	if (link)
		bpf_link__destroy(link);
	bpf_object__close(obj);
	return rc;
}
