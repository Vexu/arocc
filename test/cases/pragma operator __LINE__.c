_Pragma("pack(__LINE__)")
_Static_assert(__LINE__ == 2, "");
#pragma pack(show)

/** manifest:
syntax
args = --target=x86_64-linux-gnu

pragma operator __LINE__.c:3:14: warning: value of #pragma pack(show) == 1
*/
