#define clz(x) _Generic((x), unsigned: __builtin_clz, unsigned long: __builtin_clzl)(x)

int k(int);

int called(unsigned long a, unsigned b) {
    return clz(a) + clz(b) + (_Generic(b, unsigned: (__builtin_clz), default: k))(b);
}

int unselected(unsigned x) {
    return _Generic(x, int: __builtin_abs, default: k)(x);
}

int nested(unsigned x) {
    return _Generic(1, int: _Generic(x, unsigned: __builtin_clz, default: k), default: k)(x);
}

_Static_assert(_Generic(1.0, double: __builtin_isinf, default: 0)(__builtin_inf()), "");

void not_called(unsigned x) {
    void *a = _Generic(x, unsigned: __builtin_clz, default: 0);
    int b = _Generic(x, unsigned: __builtin_clz, default: k) + 1;
    int c = _Generic(x, unsigned: k(__builtin_clz), default: 0);
    int d = _Generic(x, unsigned: __builtin_clz + 1, default: 0);
    int e = _Generic(1, int: _Generic(x, unsigned: __builtin_clz, default: 0), default: 0);
    int f = _Generic(__builtin_clz, default: 0);
}

/** manifest:
syntax

generic builtin call.c:20:37: error: builtin function must be directly called
generic builtin call.c:21:35: error: builtin function must be directly called
generic builtin call.c:22:37: error: builtin function must be directly called
generic builtin call.c:22:63: error: expected ';', found ')'
generic builtin call.c:23:35: error: builtin function must be directly called
generic builtin call.c:23:64: error: expected ';', found ')'
generic builtin call.c:24:52: error: builtin function must be directly called
generic builtin call.c:25:22: error: builtin function must be directly called
generic builtin call.c:25:47: error: expected ';', found ')'
*/
