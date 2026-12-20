void foo(void) {
    -(__mfp8){0};
    (void)sizeof(-(__mfp8){0});
}

/** manifest:
syntax
args = --target=aarch64-linux-gnu

negate mpf8.c:2:15: error: initializing '__mfp8' from incompatible type 'int'
negate mpf8.c:2:5: error: invalid argument type '__mfp8' to unary expression
negate mpf8.c:3:28: error: initializing '__mfp8' from incompatible type 'int'
negate mpf8.c:3:18: error: invalid argument type '__mfp8' to unary expression
*/