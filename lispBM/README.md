lispBM/ has the parts of https://github.com/vedderb/lispBM that the Virtual VESC builds, commit b7e1d35 (2026-12-09).
express/lbm_color_extensions.c from https://github.com/vedderb/vesc_express, commit 7744dcd (2026-12-08).

Run update.sh to update them. vl_node.c is the Virtual VESC runtime, compiled once per simulated device.

Local change to that LispBM (qt6-port, until vedderb/lispBM has a fix): include/eval_cps_internal.h no
longer includes <stdnoreturn.h>, and it and src/eval_bc.c mark their noreturn functions with
__attribute__((__noreturn__)). The header's noreturn macro broke MSVC's setjmp.h (__declspec(noreturn)
longjmp), which eval_cps.c includes after it, so the Windows build failed. update.sh overwrites the change.
