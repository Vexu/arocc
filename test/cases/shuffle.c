typedef float v4f __attribute__((vector_size(16)));
typedef double v4d __attribute__((vector_size(16)));
typedef int v4i __attribute__((vector_size(16)));
typedef int v2i __attribute__((vector_size(8)));

void entry(void) {
    v4f a;
    v4d b;
    v4i i;
    v2i i2;
    __builtin_shuffle(a, i);
    __builtin_shuffle(a, a, i);

    __builtin_shuffle(1, i);
    __builtin_shuffle(2, 3.0f, i);
    __builtin_shuffle(a, b, i);
    __builtin_shuffle(a, b);
    __builtin_shuffle(a, 1);
    __builtin_shuffle(b, i);
    __builtin_shuffle(b, i2);
}


/** manifest:
syntax
args = --target=x86_64-linux-gnu -Wno-unused

shuffle.c:14:23: error: '__builtin_shuffle' argument must be a vector
shuffle.c:15:23: error: '__builtin_shuffle' argument must be a vector
shuffle.c:16:23: error: first two arguments to '__builtin_shuffle' must have the same type
shuffle.c:17:26: error: last argument to '__builtin_shuffle' must be an integer vector
shuffle.c:18:26: error: last argument to '__builtin_shuffle' must be an integer vector
shuffle.c:19:23: error: argument vector and mask vector of '__builtin_shuffle' must have the same number of elements
shuffle.c:20:23: error: elements of argument vector and mask vector of '__builtin_shuffle' must have the same bit size
*/
