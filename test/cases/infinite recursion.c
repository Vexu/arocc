int direct(void) {
    return direct();
}

int all_branches(int n) {
    return n ? all_branches(n - 1) : all_branches(n + 1);
}

int initializer(void) {
    int n = initializer();
    return n;
}

int unconditional_goto(void) {
    goto recurse;
    return 0;
recurse:
    return unconditional_goto();
}

int switch_fallthrough(int n) {
    switch (n) {
    case 1:
        ++n;
    default:
        return switch_fallthrough(n);
    }
}

int loop_increment(void) {
    for (; ; loop_increment())
        continue;
    return 0;
}

int base_case(int n) {
    if (!n) return 0;
    return base_case(n - 1);
}

int short_circuit(int n) {
    return n && short_circuit(n - 1);
}

int skipped_call(void) {
    return 1 || skipped_call();
}

int unevaluated(void) {
    return (int)sizeof(unevaluated());
}

int bypass_call(int n) {
    if (n) goto done;
    return bypass_call(n);
done:
    return 0;
}

int missing_default(int n) {
    switch (n) {
    case 1: return missing_default(n);
    }
    return 0;
}

int indirect(void) {
    int (*fp)(void) = indirect;
    return fp();
}

int even(int n);
int odd(int n) { return even(n); }
int even(int n) { return odd(n); }

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Winfinite-recursion"
int suppressed(void) { return suppressed(); }
#pragma GCC diagnostic pop

int restored(void) { return restored(); }

void helper(void);
void call_after_helper(void) { helper(); call_after_helper(); }

_Noreturn void stop(void);
int exit_without_recursing(int n) {
    if (n) stop();
    return exit_without_recursing(n);
}

int branch_join(int n) {
    if (n) branch_join(n);
    else helper();
    return 0;
}

int bypass_pre_label(void) {
    goto target;
    bypass_pre_label();
 target:
    return 0;
}

int nested_switch(int n) {
    switch (n) {
    case 0:
        switch (2) {
        case 1: return 0;
        default: return nested_switch(n);
        }
    default: return nested_switch(n);
    }
}

int combine(int, int);
int unordered_arguments(void) {
    return combine(unordered_arguments(), (stop(), 0));
}

int sequenced_calls(void) {
    return (sequenced_calls(), stop(), 0);
}

int constant_probe(void) {
    return __builtin_constant_p(constant_probe());
}

int dereferenced(void) {
    return (*dereferenced)();
}

int addressed(void) {
    return (&addressed)();
}

int indirect_dereferenced(void) {
    int (*fp)(void) = indirect_dereferenced;
    return (*fp)();
}

/** manifest:
syntax
args = -Winfinite-recursion

infinite recursion.c:1:18: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:5:25: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:9:23: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:14:30: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:21:31: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:30:26: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:81:20: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:84:30: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:105:26: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:121:27: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:125:26: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:129:24: warning: all paths through this function will call itself [-Winfinite-recursion]
infinite recursion.c:133:21: warning: all paths through this function will call itself [-Winfinite-recursion]
*/
