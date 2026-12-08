_Atomic(o) ;
_Atomic(__auto_type) ;
__auto_type ;
o O,;
__auto_type A,;

/** manifest:
syntax

missing declarator on invalid type.c:1:9: error: unknown type name 'o'
missing declarator on invalid type.c:1:1: warning: declaration does not declare anything [-Wmissing-declaration]
missing declarator on invalid type.c:2:9: error: '__auto_type' not allowed in type name
missing declarator on invalid type.c:2:1: warning: declaration does not declare anything [-Wmissing-declaration]
missing declarator on invalid type.c:3:1: warning: declaration does not declare anything [-Wmissing-declaration]
missing declarator on invalid type.c:4:1: error: unknown type name 'o'
missing declarator on invalid type.c:4:5: error: expected identifier or '('
missing declarator on invalid type.c:5:13: error: declaration of variable 'A' with deduced type requires an initializer
missing declarator on invalid type.c:5:1: error: '__auto_type' may only be used with a single declarator
missing declarator on invalid type.c:5:15: error: expected identifier or '('
*/
