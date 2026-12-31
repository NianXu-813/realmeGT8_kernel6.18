# SPDX-License-Identifier: GPL-2.0

obj-y += core.o syscalls.o pi.o requeue.o waitwake.o
# op13 perf: -O3 (tools/perf_tune.py)
CFLAGS_core.o += -O3 -mno-global-merge
CFLAGS_waitwake.o += -O3 -mno-global-merge
