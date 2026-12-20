void foo(int x) {
    int arr[x];
}

struct S {
    int x;
    int y[x];
};

void bar(int x) {
    int arr[2][3][x];
}

void outer(int n, int a[static n]) {}
void inner(int n, int a[2][static n]);
void pointer(int n, int (*a)[static n]);
void fixed_inner(int a[2][static 3]);
void fixed_pointer(int (*a)[static 3]);

/** manifest:
syntax
args = -Wvla

vla.c:2:13: warning: variable length array used [-Wvla]
vla.c:7:11: error: use of undeclared identifier 'x'
vla.c:11:19: warning: variable length array used [-Wvla]
vla.c:14:32: warning: variable length array used [-Wvla]
vla.c:15:27: error: 'static' used in non-outermost array type
vla.c:15:35: warning: variable length array used [-Wvla]
vla.c:16:29: error: 'static' used in non-outermost array type
vla.c:16:37: warning: variable length array used [-Wvla]
vla.c:17:26: error: 'static' used in non-outermost array type
vla.c:18:28: error: 'static' used in non-outermost array type
*/
