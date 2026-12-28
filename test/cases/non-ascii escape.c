const char arr[] = "\Ý";

/** manifest:
syntax

non-ascii escape.c:1:21: warning: unknown escape sequence '\xc3' [-Wunknown-escape-sequence]
non-ascii escape.c:1:20: warning: illegal character encoding in character literal [-Winvalid-source-encoding]
*/

