void foo(__auto_type arg, char *name) {
    _Static_assert(sizeof(__PRETTY_FUNCTION__) == sizeof("void foo(int, char *)"), "");
}

/** manifest:
syntax

__pretty_function__ with invalid parameter type.c:1:10: error: '__auto_type' not allowed in function prototype
*/
