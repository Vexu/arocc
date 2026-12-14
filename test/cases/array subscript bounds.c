int x = "abc"[4];

/** manifest:
syntax

array subscript bounds.c:1:14: warning: array index 4 is past the end of the array [-Warray-bounds]
 */
