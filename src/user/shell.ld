ENTRY(_start)

SECTIONS {
    .text 0 : {
        KEEP(*(.text.start))
        *(.text .text.*)
        *(.rodata .rodata.*)
    }
    .data : { *(.data .data.*) *(.bss .bss.*) *(COMMON) }
    ASSERT(SIZEOF(.data) == 0, "The built-in a.out shell has a text-only layout")
    /DISCARD/ : { *(.eh_frame*) *(.comment*) *(.note*) }
}
