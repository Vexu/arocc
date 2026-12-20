const char arr[] = "\Ý";
const char concat[] = "\Ý" "";
const __CHAR16_TYPE__ utf16[] = u"a\😀b";
const __CHAR16_TYPE__ wide_concat[] = u"" "\Ý";
unsigned int utf32 = U'\😀';
int ordinary = '\Ý';

#pragma GCC diagnostic ignored "-Wunknown-escape-sequence"
_Static_assert(sizeof "\Ý\n" == 4, "preserve UTF-8 bytes with the warning disabled");
#pragma GCC diagnostic warning "-Wunknown-escape-sequence"

const char after_utf8[] = "é\Ý\😀";
const __CHAR16_TYPE__ multiple[] = u"\Ý\😀";
_Static_assert(sizeof multiple == 2, "incomplete after invalid initializer");
unsigned int multiple_char = U'\Ý\😀';

#define INNER "\Ý"
#define OUTER INNER
const char macro[] = OUTER;

#define ID(x) x
#define FORWARD(y) ID(y)
const char arg[] = ID("\Ý");
const char forwarded[] = FORWARD(INNER);
#define CALL(m, x) m(x)
const char indirect[] = CALL(ID, "\Ý");

_Static_assert(U'\Ý' == 0, "invalid literal must not fold");
_Static_assert('\Ý' == 0xC39D, "ordinary character literal still folds");

/** manifest:
syntax

non-ASCII escape sequences.c:1:21: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:1:23: warning: illegal character encoding in string literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:2:24: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:2:26: warning: illegal character encoding in string literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:3:36: warning: unknown escape sequence '\xFFFFFFF0' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:3:38: error: illegal character encoding in string literal
non-ASCII escape sequences.c:4:44: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:4:46: error: illegal character encoding in string literal
non-ASCII escape sequences.c:5:24: warning: unknown escape sequence '\xFFFFFFF0' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:5:22: error: illegal character encoding in character literal
non-ASCII escape sequences.c:6:17: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:6:16: warning: illegal character encoding in character literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:6:16: warning: multi-character character constant [-Wmultichar]
non-ASCII escape sequences.c:9:26: warning: illegal character encoding in string literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:12:30: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:12:32: warning: illegal character encoding in string literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:12:33: warning: unknown escape sequence '\xFFFFFFF0' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:12:35: warning: illegal character encoding in string literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:13:38: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:13:40: error: illegal character encoding in string literal
non-ASCII escape sequences.c:13:41: warning: unknown escape sequence '\xFFFFFFF0' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:13:43: error: illegal character encoding in string literal
non-ASCII escape sequences.c:14:23: error: invalid application of 'sizeof' to an incomplete type 'const unsigned short[]'
non-ASCII escape sequences.c:15:32: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:15:30: error: illegal character encoding in character literal
non-ASCII escape sequences.c:15:35: warning: unknown escape sequence '\xFFFFFFF0' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:15:30: error: illegal character encoding in character literal
non-ASCII escape sequences.c:15:30: error: Unicode character literals may not contain multiple characters
non-ASCII escape sequences.c:19:22: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:18:15: note: expanded from macro 'OUTER'
non-ASCII escape sequences.c:17:16: note: expanded from macro 'INNER'
non-ASCII escape sequences.c:19:22: warning: illegal character encoding in string literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:18:15: note: expanded from macro 'OUTER'
non-ASCII escape sequences.c:17:18: note: expanded from macro 'INNER'
non-ASCII escape sequences.c:23:24: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:21:15: note: expanded from macro 'ID'
non-ASCII escape sequences.c:23:26: warning: illegal character encoding in string literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:21:15: note: expanded from macro 'ID'
non-ASCII escape sequences.c:24:34: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:17:16: note: expanded from macro 'INNER'
non-ASCII escape sequences.c:22:23: note: expanded from macro 'FORWARD'
non-ASCII escape sequences.c:21:15: note: expanded from macro 'ID'
non-ASCII escape sequences.c:24:34: warning: illegal character encoding in string literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:17:18: note: expanded from macro 'INNER'
non-ASCII escape sequences.c:22:23: note: expanded from macro 'FORWARD'
non-ASCII escape sequences.c:21:15: note: expanded from macro 'ID'
non-ASCII escape sequences.c:26:35: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:25:22: note: expanded from macro 'CALL'
non-ASCII escape sequences.c:21:15: note: expanded from macro 'ID'
non-ASCII escape sequences.c:26:37: warning: illegal character encoding in string literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:25:22: note: expanded from macro 'CALL'
non-ASCII escape sequences.c:21:15: note: expanded from macro 'ID'
non-ASCII escape sequences.c:28:18: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:28:16: error: illegal character encoding in character literal
non-ASCII escape sequences.c:29:17: warning: unknown escape sequence '\xFFFFFFC3' [-Wunknown-escape-sequence]
non-ASCII escape sequences.c:29:16: warning: illegal character encoding in character literal [-Winvalid-source-encoding]
non-ASCII escape sequences.c:29:16: warning: multi-character character constant [-Wmultichar]
*/
