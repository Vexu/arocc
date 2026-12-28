#define FOO
#include FOO

#define INVALID ) 0
#include_next INVALID

/** manifest:
expand_error

empty computed include.c:2:10: error: expected "FILENAME" or <FILENAME>
empty computed include.c:5:2: warning: #include_next in primary source file; will search from start of include path [-Winclude-next-outside-header]
empty computed include.c:5:15: error: expected "FILENAME" or <FILENAME>
empty computed include.c:4:17: note: expanded from here
*/
