void foo(void) {
    ++(__mfp8){0};  
}

/** manifest:
syntax
args = --target=aarch64-linux-gnu

plusplus mpf8.c:2:16: error: initializing '__mfp8' from incompatible type 'int'
plusplus mpf8.c:2:5: error: invalid argument type '__mfp8' to unary expression
plusplus mpf8.c:2:5: error: invalid argument type '__mfp8' to unary expression
*/