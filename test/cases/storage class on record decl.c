struct Foo { int a; };
struct{extern Foo int a; extern Bar b; } a;

/** manifest:
syntax

storage class on record decl.c:2:8: error: type name does not allow storage class specifier to be specified
storage class on record decl.c:2:15: error: must use 'struct' tag to refer to type 'Foo'
storage class on record decl.c:2:19: error: cannot combine with previous 'type-name' specifier
storage class on record decl.c:2:26: error: type name does not allow storage class specifier to be specified
storage class on record decl.c:2:33: error: unknown type name 'Bar'
*/
