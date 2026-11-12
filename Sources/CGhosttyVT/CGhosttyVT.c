#include "CGhosttyVT.h"

// The Swift wrapper is written against the 1.x C ABI.
_Static_assert(GHOSTTY_VT_VERSION_MAJOR == 1,
               "CGhosttyVT expects libghostty-vt 1.x headers");

const char *cghosttyvt_header_version(void) {
  return GHOSTTY_VT_VERSION;
}
