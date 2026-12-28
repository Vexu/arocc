_Atomic(_()) a;

typedef long T;
_Atomic(int(_Atomic(void), T)) b;

/** manifest:
syntax
args = -std=c23

atomic invalid function types.c:1:9: error: unknown type name '_'
atomic invalid function types.c:1:1: error: _Atomic cannot be applied to function type 'int ()'
atomic invalid function types.c:4:13: error: _Atomic cannot be applied to incomplete type 'void'
atomic invalid function types.c:4:1: error: _Atomic cannot be applied to function type 'int (int, T)' (aka 'int (int, long)')
*/
