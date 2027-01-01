const int x = 42;
const int *const p = &x;
const int *const *q = &p;

int a[1];
int **invalid = &(int *)a;

/** manifest:
syntax
args = --target=x86_64-linux-gnu

address of constant.c:6:17: error: cannot take the address of an rvalue
*/
