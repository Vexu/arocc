struct Foo { int a; };
struct{extern Foo int a; extern Bar b; } a;
struct { __auto_type auto __auto_type a; } b;

enum: r {
    A
};
enum: __auto_type {
    B
};
enum: auto {
    C
};

int aa = __builtin_types_compatible_p(r, int);
int bb = sizeof(const __auto_type);
int cc = sizeof(const auto);

/** manifest:
syntax
args = -std=c23

typename invalid specifier.c:2:8: error: type name does not allow storage class specifier to be specified
typename invalid specifier.c:2:15: error: must use 'struct' tag to refer to type 'Foo'
typename invalid specifier.c:2:19: error: cannot combine with previous 'type-name' specifier
typename invalid specifier.c:2:26: error: type name does not allow storage class specifier to be specified
typename invalid specifier.c:2:33: error: unknown type name 'Bar'
typename invalid specifier.c:3:10: error: '__auto_type' not allowed in struct member
typename invalid specifier.c:3:22: error: cannot combine with previous '__auto_type' specifier
typename invalid specifier.c:3:27: error: cannot combine with previous '__auto_type' specifier
typename invalid specifier.c:5:7: error: unknown type name 'r'
typename invalid specifier.c:8:7: error: '__auto_type' not allowed in enum's underlying type
typename invalid specifier.c:11:7: error: 'auto' not allowed in enum's underlying type
typename invalid specifier.c:15:39: error: unknown type name 'r'
typename invalid specifier.c:16:17: error: '__auto_type' not allowed in type name
typename invalid specifier.c:17:17: error: 'auto' not allowed in type name
*/
