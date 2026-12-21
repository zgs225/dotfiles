/* LD_PRELOAD entry stubs for the QFileDialog static convenience functions
 * that DingTalk's bundled Qt 5.15 imports:
 *   getOpenFileName, getOpenFileNames, getSaveFileName, getExistingDirectory
 *
 * Each function returns a non-trivial Qt type (QString / QStringList), so the
 * Itanium C++ ABI passes a hidden return slot in %rdi and the QWidget *parent
 * argument in %rsi.  The stub saves all argument registers, calls
 * qtfix_dialog_prepare(parent) to temporarily append the dialog-scoped QSS to
 * the parent widget's style sheet, invokes the real Qt function with the
 * original arguments, restores the parent style sheet, and returns the real
 * function's %rax (the hidden return slot pointer).
 */
    .text

.macro DTDIALOG_STUB sym, realptr
    .globl \sym
    .type \sym, @function
    .p2align 4
\sym:
    endbr64
    subq $88, %rsp
    movq 96(%rsp), %rax
    movq %rax, 0(%rsp)
    movq %rdi, 8(%rsp)
    movq %rsi, 16(%rsp)
    movq %rdx, 24(%rsp)
    movq %rcx, 32(%rsp)
    movq %r8, 40(%rsp)
    movq %r9, 48(%rsp)
    movq %rsi, %rdi
    call qtfix_dialog_prepare
    movq %rax, 56(%rsp)
    movq 8(%rsp), %rdi
    movq 16(%rsp), %rsi
    movq 24(%rsp), %rdx
    movq 32(%rsp), %rcx
    movq 40(%rsp), %r8
    movq 48(%rsp), %r9
    movq \realptr(%rip), %rax
    call *%rax
    movq %rax, 64(%rsp)
    movq 56(%rsp), %rdi
    call qtfix_dialog_restore
    movq 64(%rsp), %rax
    addq $88, %rsp
    ret
    .size \sym, .-\sym
.endm

DTDIALOG_STUB _ZN11QFileDialog15getOpenFileNameEP7QWidgetRK7QStringS4_S4_PS2_6QFlagsINS_6OptionEE, qtfix_real_getOpenFileName
DTDIALOG_STUB _ZN11QFileDialog16getOpenFileNamesEP7QWidgetRK7QStringS4_S4_PS2_6QFlagsINS_6OptionEE, qtfix_real_getOpenFileNames
DTDIALOG_STUB _ZN11QFileDialog15getSaveFileNameEP7QWidgetRK7QStringS4_S4_PS2_6QFlagsINS_6OptionEE, qtfix_real_getSaveFileName
DTDIALOG_STUB _ZN11QFileDialog20getExistingDirectoryEP7QWidgetRK7QStringS4_6QFlagsINS_6OptionEE, qtfix_real_getExistingDirectory

    .section .note.GNU-stack,"",@progbits
