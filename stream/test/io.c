#include "env.h"
#include <errno.h>
#include <sys/socket.h>
#include <unistd.h>

#define read env_read
#define write env_write
#define shutdown env_shutdown
#define setsockopt env_setsockopt
#include "../io.c"
