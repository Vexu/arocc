#define f00(...)__VA_OPT__(s 0)
f00(0)

/** manifest:
syntax

va_opt whitespace diagnostic.c:2:1: error: type specifier missing, defaults to 'int'; ISO C99 and later do not support implicit int [-Wimplicit-int]
va_opt whitespace diagnostic.c:1:28: note: expanded from here
va_opt whitespace diagnostic.c:2:1: error: expected ';', found 'a number'
va_opt whitespace diagnostic.c:1:30: note: expanded from here
*/
