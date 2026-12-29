struct A {
    int x;
};
struct B {
    struct A a;
    int y;
};

int *p = (int []){2, 4};

void foo(struct A *a) {
    (void)a;
}
void bar(void) {
    int a = (struct B){
        .y = 1,
        .a = {.x = 2},
    }.a.x;
    int b = (int []){1,2,3,4,5}[4];
    int c = (int []){1,2,3,4,5}[10];
    foo(&(struct A){.x = 42});

    char *str1 = "string 1";
    char *str2 = (char []){"string 2"};
    const char *str3 = (const char []){"string 3"};
}

void baz() {
    &(register int){0};
    &(static thread_local int){0};
    &(extern int){0};
}

unsigned long qux(unsigned long x) {
    return ((union{unsigned long _x;}){x})._x;
}

_Static_assert(sizeof ((char [3]){"foo"}) == 3, "");

auto invalid_global = (register int){1};

void invalid_literal_type(void) {
    (void)(_Atomic()){missing};
    (void)sizeof (_Atomic()){0};
}

/** manifest:
syntax
args = -std=c23

compound literals.c:20:32: warning: array index 10 is past the end of the array [-Warray-bounds]
compound literals.c:29:5: error: address of register variable requested
compound literals.c:30:5: warning: expression result unused [-Wunused-value]
compound literals.c:31:7: error: compound literal cannot have extern storage class
compound literals.c:40:37: error: file scope compound literal specifies 'register'
compound literals.c:43:20: error: expected a type
compound literals.c:43:23: error: use of undeclared identifier 'missing'
compound literals.c:44:27: error: expected a type
*/
