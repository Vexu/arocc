implicit typedef: '__int128'
 name: __int128_t

implicit typedef: 'unsigned __int128'
 name: __uint128_t

implicit typedef: '*char'
 name: __builtin_ms_va_list

implicit typedef: '[1]struct __va_list_tag'
 name: __builtin_va_list

implicit typedef: 'struct __NSConstantString_tag'
 name: __NSConstantString

implicit typedef: 'long double'
 name: __float80

variable: 'const int'
 name: x
 init:
  int_literal: 'int' (value: 42)

variable: 'const *const int'
 name: p
 init:
  addr_of_expr: '*const int' (value: &x)
   operand:
    decl_ref_expr: 'const int' lvalue (value: 42)
     name: x

variable: '*const *const int'
 name: q
 init:
  addr_of_expr: '*const *const int' (value: &p)
   operand:
    decl_ref_expr: 'const *const int' lvalue (value: &x)
     name: p

variable: '[1]int'
 name: a

variable: '**int'
 name: invalid
 init:
  addr_of_expr: '**int'
   operand:
    cast: (no_op) '*int' (value: &a)
      implicit cast: (array_to_pointer) 'decayed *[1]int'
        decl_ref_expr: '[1]int' lvalue
         name: a

