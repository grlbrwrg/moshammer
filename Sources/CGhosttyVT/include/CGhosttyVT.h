// Umbrella header for the CGhosttyVT module: the vendored libghostty-vt C API.
//
// The headers under ghostty/ are copied unmodified from the libghostty-vt
// release by Scripts/fetch-ghostty-vt.sh. Do not edit them by hand.
#ifndef CGHOSTTYVT_H
#define CGHOSTTYVT_H

// We always link the static archive.
#ifndef GHOSTTY_STATIC
#define GHOSTTY_STATIC 1
#endif

#include <ghostty/vt.h>

#ifdef __cplusplus
extern "C" {
#endif

/// The libghostty-vt version of the vendored headers (GHOSTTY_VT_VERSION).
/// Compare with ghostty_version() to detect a header/archive mismatch.
const char *cghosttyvt_header_version(void);

#ifdef __cplusplus
}
#endif

#endif /* CGHOSTTYVT_H */
