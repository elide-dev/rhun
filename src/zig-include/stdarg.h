#pragma once
// Zig's C backend needs the compiler va_list operations. Cosmopolitan's
// stdarg.h also imports stdio prototypes, which the backend declares itself.
typedef __builtin_va_list va_list;
#define va_start(v, p) __builtin_va_start(v, p)
#define va_arg(v, t) __builtin_va_arg(v, t)
#define va_end(v) __builtin_va_end(v)
#define va_copy(a, b) __builtin_va_copy(a, b)
