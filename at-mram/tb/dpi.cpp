// Wally's ROM/RAM models import this helper; Verilator needs a definition at link time.
#include <cstdlib>
extern "C" const char* getenvval(const char* name) {
  const char* v = std::getenv(name);
  return v ? v : "";
}
