#include <stdatomic.h>

static _Atomic int dialer = -1;

void sl_vmm_keep_dialer(int fd) { dialer = fd; }
int sl_vmm_dialer(void) { return dialer; }
