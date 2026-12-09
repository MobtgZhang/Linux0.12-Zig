.code32
.text
.global _start

.macro syscall number, first=$0, second=$0, third=$0
    mov $\number, %eax
    mov \first, %ebx
    mov \second, %ecx
    mov \third, %edx
    int $0x80
.endm

.macro success
    test %eax, %eax
    jnz failed
.endm

_start:
    cmpl $2, (%esp)
    je swap_probe
    sub $128, %esp
    mov %esp, %edi

    syscall 59, %edi
    success
    cmpl $0x756e694c, (%edi)
    jne failed
    cmpb $'0', 18(%edi)
    jne failed
    cmpl $0x32312e30, 27(%edi)
    jne failed

    syscall 74, $(new_hostname-_start), $9
    cmp $-22, %eax
    jne failed
    syscall 74, $(new_hostname-_start), $7
    success
    syscall 59, %edi
    success
    cmpl $0x2d696261, 9(%edi)
    jne failed
    syscall 74, $(orig_hostname-_start), $5
    success

    syscall 76, $2, %edi
    success
    cmpl $0x7fffffff, (%edi)
    jne failed
    movl $4096, (%edi)
    movl $8192, 4(%edi)
    syscall 75, $2, %edi
    success
    syscall 76, $-1, %edi
    cmp $-22, %eax
    jne failed

    syscall 2
    test %eax, %eax
    js failed
    jnz parent
    syscall 76, $2, %edi
    success
    cmpl $4096, (%edi)
    jne failed
    cmpl $8192, 4(%edi)
    jne failed
    syscall 1

parent:
    mov %eax, %esi
    syscall 7, %esi, %edi
    cmp %esi, %eax
    jne failed
    cmpl $0, (%edi)
    jne failed
    syscall 43, %edi
    test %eax, %eax
    jle failed
    syscall 77, $-1, %edi
    success
    syscall 77, $1, %edi
    cmp $-22, %eax
    jne failed

    mov $24, %esi
fork_batch:
    syscall 2
    test %eax, %eax
    js failed
    jz session_child
    dec %esi
    jnz fork_batch

    mov $24, %esi
wait_batch:
    syscall 7, $-1, %edi
    test %eax, %eax
    jle failed
    cmpl $0, (%edi)
    jne failed
    dec %esi
    jnz wait_batch
    jmp batch_done

session_child:
    syscall 66
    test %eax, %eax
    jle failed
    syscall 5, $(tty-_start)
    cmp $-11, %eax
    jne failed
    syscall 54, $0, $0x5410, %edi
    cmp $-25, %eax
    jne failed
    syscall 1

batch_done:
    syscall 5, $(raw_device-_start), $2
    test %eax, %eax
    js failed
    mov %eax, %ebp
    syscall 19, %ebp, $510
    cmp $510, %eax
    jne failed
    syscall 4, %ebp, $(raw_marker-_start), $4
    cmp $4, %eax
    jne failed
    syscall 19, %ebp, $508
    cmp $508, %eax
    jne failed
    syscall 3, %ebp, %edi, $8
    cmp $8, %eax
    jne failed
    cmpw $0, (%edi)
    jne failed
    cmpl $0x44434241, 2(%edi)
    jne failed
    cmpw $0, 6(%edi)
    jne failed
    syscall 6, %ebp
    success

    syscall 5, $(timestamp_file-_start)
    test %eax, %eax
    js failed
    mov %eax, %ebp
    syscall 28, %ebp, %edi
    success
    mov 28(%edi), %esi
    syscall 30, $(timestamp_file-_start), $(requested_times-_start)
    success
    syscall 28, %ebp, %edi
    success
    cmpl $1111111111, 20(%edi)
    jne failed
    cmpl $1222222222, 24(%edi)
    jne failed
    cmp %esi, 28(%edi)
    jne failed
    syscall 3, %ebp, %edi, $1
    cmp $1, %eax
    jne failed
    syscall 28, %ebp, %edi
    success
    cmpl $1111111111, 20(%edi)
    je failed
    cmpl $1222222222, 24(%edi)
    jne failed
    syscall 6, %ebp
    success

    syscall 42, %edi
    success
    mov 0(%edi), %ebp
    mov 4(%edi), %esi
    syscall 2
    test %eax, %eax
    js failed
    jz orphan_parent
    mov %eax, 32(%edi)
    syscall 6, %esi
    success
    syscall 7, 32(%edi), %edi
    cmp 32(%edi), %eax
    jne failed
    cmpl $0, (%edi)
    jne failed
    syscall 3, %ebp, %edi, $1
    cmp $1, %eax
    jne failed
    cmpb $'H', (%edi)
    jne failed
    syscall 6, %ebp
    success
    jmp orphan_done

orphan_parent:
    syscall 6, %ebp
    success
    syscall 2
    test %eax, %eax
    js failed
    jz orphan_member
    mov %eax, %ebp
    syscall 7, %ebp, %edi, $2
    cmp %ebp, %eax
    jne failed
    cmpl $0x137f, (%edi)
    jne failed
    syscall 1

orphan_member:
    syscall 57
    success
    syscall 48, $1, $(orphan_hangup-_start)
    success
    syscall 20
    mov %eax, %ebp
    syscall 37, %ebp, $19
    jmp failed

orphan_hangup:
    syscall 4, %esi, $(hangup_marker-_start), $1
    cmp $1, %eax
    jne failed
    syscall 1

orphan_done:
    syscall 54, $0, $0x5401, %edi
    success
    orl $0x100, 12(%edi)
    syscall 54, $0, $0x5402, %edi
    success
    syscall 54, $0, $0x540f, %edi
    success
    mov (%edi), %ebp
    syscall 2
    test %eax, %eax
    js failed
    jz background_tty
    mov %eax, %esi
    mov %esi, 4(%edi)
    syscall 7, %esi, %edi, $2
    cmp %esi, %eax
    jne failed
    cmpl $0x167f, (%edi)
    jne failed
    lea 4(%edi), %edx
    syscall 54, $0, $0x5410, %edx
    success
    syscall 37, %esi, $18
    success
    syscall 7, %esi, %edi
    cmp %esi, %eax
    jne failed
    cmpl $0, (%edi)
    jne failed
    mov %ebp, (%edi)
    syscall 54, $0, $0x5410, %edi
    success
    syscall 54, $0, $0x5401, %edi
    success
    andl $~0x100, 12(%edi)
    syscall 54, $0, $0x5402, %edi
    success
    jmp background_tty_done

background_tty:
    syscall 57
    success
    syscall 69, $0x200000
    success
    syscall 4, $1, $(tty_marker-_start), $(tty_marker_end-tty_marker)
    cmp $-5, %eax
    jne failed
    syscall 73, %edi
    success
    cmpl $0x200000, (%edi)
    jne failed
    syscall 54, $0, $0x5401, %edi
    success
    syscall 54, $0, $0x5402, %edi
    success
    syscall 48, $22, $1
    success
    syscall 69
    cmp $0x200000, %eax
    jne failed
    syscall 4, $1, $(tty_marker-_start), $(tty_marker_end-tty_marker)
    cmp $-5, %eax
    jne failed
    syscall 48, $22, $(tty_handler-_start), $(tty_restorer-_start)
    cmp $1, %eax
    jne failed
    movl $0, 40(%edi)
    syscall 4, $1, $(tty_marker-_start), $(tty_marker_end-tty_marker)
    cmp $-4, %eax
    jne failed
    cmpl $22, 40(%edi)
    jne failed
    syscall 4, $1, $(tty_marker-_start), $(tty_marker_end-tty_marker)
    cmp $(tty_marker_end-tty_marker), %eax
    jne failed
    syscall 1

tty_handler:
    mov 4(%esp), %eax
    mov %eax, 40(%edi)
    ret

tty_restorer:
    add $4, %esp
    pop %eax
    pop %ecx
    pop %edx
    popfl
    ret

background_tty_done:
    lea 8(%edi), %esi
    syscall 78, %edi, %esi
    success
    mov 0(%edi), %ebp
    mov 4(%edi), %esi
    movl $1700000000, (%edi)
    movl $250000, 4(%edi)
    syscall 79, %edi
    success
    syscall 78, %edi
    success
    cmpl $1700000000, (%edi)
    jne failed
    cmpl $250000, 4(%edi)
    jb failed
    mov %ebp, (%edi)
    mov %esi, 4(%edi)
    syscall 79, %edi
    success

    syscall 61, $(jail-_start)
    success
    syscall 12, $(root-_start)
    success
    syscall 18, $(dotdot-_start), %edi
    success
    mov (%edi), %ebp
    syscall 18, $(root-_start), %edi
    success
    cmp (%edi), %ebp
    jne failed
    syscall 18, $(outside-_start), %edi
    cmp $-2, %eax
    jne failed

    movw $77, (%edi)
    syscall 81, $1, %edi
    success
    syscall 71, $42, $43
    success
    syscall 50
    cmp $43, %eax
    jne failed
    syscall 46, $42
    success
    syscall 70, $1000, $1001
    success
    syscall 24
    cmp $1000, %eax
    jne failed
    syscall 49
    cmp $1001, %eax
    jne failed
    syscall 23, $1000
    success
    syscall 23, $0
    cmp $-1, %eax
    jne failed
    syscall 47
    cmp $42, %eax
    jne failed
    syscall 50
    cmp $42, %eax
    jne failed
    syscall 80
    cmp $1, %eax
    jne failed
    movw $0, (%edi)
    syscall 80, $1, %edi
    cmp $1, %eax
    jne failed
    cmpw $77, (%edi)
    jne failed
    syscall 81
    cmp $-1, %eax
    jne failed

    syscall 5, $(inside-_start), $0
    test %eax, %eax
    js failed
    mov %eax, %ebp
    syscall 3, %ebp, %edi, $6
    cmp $6, %eax
    jne failed
    cmpl $0x6c6c6548, (%edi)
    jne failed
    syscall 6, %ebp
    success
    syscall 5, $(private-_start), $0
    cmp $-13, %eax
    jne failed
    syscall 8, $(owned_file-_start), $0644
    test %eax, %eax
    js failed
    mov %eax, %ebp
    syscall 6, %ebp
    success

    syscall 4, $1, $(passed_message-_start), $(passed_end-passed_message)
    syscall 1

swap_probe:
    syscall 45, $0x03b00000
    cmp $0x03b00000, %eax
    jne failed
    mov $0x1000, %esi
fill_pages:
    mov %esi, (%esi)
    add $0x1000, %esi
    cmp $0x03b00000, %esi
    jb fill_pages

    mov $0x1000, %esi
check_pages:
    cmp (%esi), %esi
    jne failed
    add $0x1000, %esi
    cmp $0x03b00000, %esi
    jb check_pages

    syscall 4, $1, $(swap_message-_start), $(swap_end-swap_message)
    syscall 1

failed:
    syscall 4, $2, $(failed_message-_start), $(failed_end-failed_message)
    syscall 1, $1

orig_hostname: .ascii "linux"
new_hostname: .ascii "abi-zig"
raw_device: .asciz "/dev/fd0"
raw_marker: .ascii "ABCD"
hangup_marker: .ascii "H"
tty_marker: .ascii "Terminal job control passed\n"
tty_marker_end:
timestamp_file: .asciz "/tmp/port/one"
requested_times: .long 1111111111, 1222222222
jail: .asciz "/tmp/port"
root: .asciz "/"
dotdot: .asciz "/.."
outside: .asciz "/../bin/sh"
inside: .asciz "/inside"
private: .asciz "/two"
owned_file: .asciz "/sub/owned"
tty: .asciz "/dev/tty"
passed_message: .ascii "ABI probe passed\n"
passed_end:
swap_message: .ascii "Swap probe passed\n"
swap_end:
failed_message: .ascii "ABI probe failed\n"
failed_end:
