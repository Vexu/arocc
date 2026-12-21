static_assert(_Generic(long, long: 1, default: 0));
static_assert(_Generic(const int, int: 0, const int: 1));
static_assert(_Generic(int[2], float[2]: 0, int[2]: 1, int *: 0));
static_assert(_Generic(void(int), void(int): 1));
static_assert(_Generic(const int (*)[2], int (*)[2]: 0, const int (*)[2]: 1));
static_assert(_Generic(void (*)(int (*)[4]), void (*)(float (*)[4]): 0, default: 1));

typedef int T;
static_assert(_Generic(T, int: 1));
void f(void) {
    float T = 0;
    static_assert(_Generic(T, float: 1));
}

int ambiguous = _Generic(int[], int[2]: 1, int[3]: 2);

#pragma GCC diagnostic warning "-Wpre-c2y-compat"
static_assert(_Generic(void, void: 1));

/** manifest:
syntax
args = -std=c2y

c2y generic type.c:15:26: error: controlling type 'int []' compatible with multiple generic association types
c2y generic type.c:18:24: warning: passing a type argument as the first operand to '_Generic' is incompatible with C standards before C2y [-Wpre-c2y-compat]
*/
