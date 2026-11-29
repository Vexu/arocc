static void named_break(int a) {
    loop: while (true) {
        while (true) {
            if (a) continue loop;
        }
        break loop;
    }
    sw: switch (a) {
        case 1:
            break sw;
        case 2:
            continue sw;
    }
    other:;
    for (;;) {
        #pragma GCC diagnostic warning "-Wc2y-extensions"
        continue other;
    }
}

#pragma GCC diagnostic ignored "-Wc2y-extensions"

static void nested_labels(int a) {
    outer: while (a) {
        inner: while (a) {
            if (a) break outer;
            if (!a) continue outer;
            break inner;
        }
    }
    for_outer: for (int i = 0; i < a; ++i) {
        do_inner: do {
            switch (a) {
                case 1: break for_outer;
                case 2: break do_inner;
                case 3: continue for_outer;
                default: break;
            }
        } while (a);
    }
}

static void adjacent_labels(int a) {
    one: two: while (a) {
        if (a) break one;
        if (!a) continue two;
    }
    three: four: switch (a) {
        case 1: break three;
        case 2: break four;
        case 3: continue four;
    }
}

static void out_of_scope(int a) {
    while (a) {
        break later;
    }
    later: while (a) {}
    block: {
        break block;
    }
}

static void condition_labels(int a) {
    loop_cond: while (({ if (a) break loop_cond; 1; })) {}
    outer_cond: while (a) {
        while (({ if (a) break outer_cond; 1; })) {}
    }
}

static void previous_loop_label(int a) {
    earlier: while (a) {
        break earlier;
    }
    while (a) {
        break earlier;
    }
}

static void labels_through_case(int a) {
    switch (a) {
        first: case 1: default:
            while (a) {
                if (a) break first;
            }
    }
}

/** manifest:
syntax
args = -std=c2y

c2y named break.c:12:22: error: 'continue' label refers to a switch statement
c2y named break.c:17:18: warning: named 'continue' is a C2y extension [-Wc2y-extensions]
c2y named break.c:17:18: error: 'continue' label does not name an enclosing loop or switch
c2y named break.c:51:26: error: 'continue' label refers to a switch statement
c2y named break.c:57:15: error: 'break' label does not name an enclosing loop or switch
c2y named break.c:61:15: error: 'break' label does not name an enclosing loop or switch
c2y named break.c:66:39: error: 'break' label does not name an enclosing loop or switch
c2y named break.c:77:15: error: 'break' label does not name an enclosing loop or switch
*/
