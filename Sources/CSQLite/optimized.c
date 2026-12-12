#include "optimized.h"

int csqlite_compiled_optimized(void) {
#ifdef __OPTIMIZE__
  return 1;
#else
  return 0;
#endif
}
