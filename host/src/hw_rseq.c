// The hardware counter profiler's rseq-guarded rdpmc (src/hw_counters.zig has the reasoning). It lives in C because the
// critical section must be one contiguous run of instructions between known labels, and the Zig self-hosted backend
// ignores module-level assembly. x86-64 Linux only; every other target compiles this file to nothing.
#if defined(__x86_64__) && defined(__linux__)
#include <stdint.h>

// perf_event_mmap_page: index at 12, capabilities at 40 with cap_user_rdpmc as bit 2 (hw_counters.zig asserts all three).
// uint32_t gk_hw_rdpmc_guarded(page rdi, rseq_cs slot rsi, rseq_cs descriptor rdx, out rcx):
// 0 read into *out, 1 nothing to read, 2 aborted (preempted, migrated or signalled inside the section).
// The arming store is the last instruction before gk_hw_rseq_start: an event right after it has the instruction pointer
// inside the section and aborts it, and one before it finds rseq_cs unarmed (the whole section then runs on one CPU).
// So there is no cpu_id_start compare.
__asm__(
    ".pushsection .text.gk_hw_rseq,\"ax\",@progbits\n"
    ".globl gk_hw_rdpmc_guarded\n"
    ".hidden gk_hw_rdpmc_guarded\n"
    ".type gk_hw_rdpmc_guarded,@function\n"
    ".globl gk_hw_rseq_start\n"
    ".hidden gk_hw_rseq_start\n"
    ".globl gk_hw_rseq_end\n"
    ".hidden gk_hw_rseq_end\n"
    ".globl gk_hw_rseq_abort\n"
    ".hidden gk_hw_rseq_abort\n"
    "gk_hw_rdpmc_guarded:\n"
    "    movq %rcx, %r8\n"
    "    movq %rdx, (%rsi)\n"            // arm: rseq->rseq_cs = descriptor
    "gk_hw_rseq_start:\n"
    "    movl 12(%rdi), %ecx\n"          // page->index
    "    testl %ecx, %ecx\n"
    "    jz .Lgk_hw_none\n"
    "    movq 40(%rdi), %rax\n"          // page->capabilities
    "    testl $4, %eax\n"               // cap_user_rdpmc
    "    jz .Lgk_hw_none\n"
    "    decl %ecx\n"
    "    rdpmc\n"                        // the only instruction that can fault
    "gk_hw_rseq_end:\n"
    "    movq $0, (%rsi)\n"
    "    shlq $32, %rdx\n"
    "    movl %eax, %eax\n"
    "    orq %rdx, %rax\n"
    "    movq %rax, (%r8)\n"
    "    xorl %eax, %eax\n"
    "    ret\n"
    "    .long 0x53053053\n"             // the rseq signature must precede the abort address
    "gk_hw_rseq_abort:\n"
    "    movq $0, (%rsi)\n"
    "    movl $2, %eax\n"
    "    ret\n"
    ".Lgk_hw_none:\n"
    "    movq $0, (%rsi)\n"
    "    movl $1, %eax\n"
    "    ret\n"
    ".size gk_hw_rdpmc_guarded, .-gk_hw_rdpmc_guarded\n"
    ".popsection\n");

uintptr_t gk_hw_thread_pointer(void) { return (uintptr_t)__builtin_thread_pointer(); }
#endif
