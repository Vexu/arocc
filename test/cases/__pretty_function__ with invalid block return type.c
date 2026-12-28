float ^foo(void) {
    _Static_assert(sizeof(__PRETTY_FUNCTION__) == sizeof("int foo(void)"), "");
}

/** manifest:
syntax
args = -fblocks

__pretty_function__ with invalid block return type.c:1:11: error: block pointer to non-function type is invalid
*/
