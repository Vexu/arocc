struct Foo { int a; };
struct{extern Foo int a; extern Bar b; } a;
struct { __auto_type auto __auto_type a; } b;

/** manifest:
syntax
args = -std=c23

storage class on record decl.c:2:8: error: type name does not allow storage class specifier to be specified
storage class on record decl.c:2:15: error: must use 'struct' tag to refer to type 'Foo'
storage class on record decl.c:2:19: error: cannot combine with previous 'type-name' specifier
storage class on record decl.c:2:26: error: type name does not allow storage class specifier to be specified
storage class on record decl.c:2:33: error: unknown type name 'Bar'
storage class on record decl.c:3:10: error: '__auto_type' not allowed in struct member
storage class on record decl.c:3:22: error: cannot combine with previous '__auto_type' specifier
storage class on record decl.c:3:27: error: cannot combine with previous '__auto_type' specifier
*/
