#pragma once
#include <stddef.h>
#include <sys/socket.h>
#include <sys/types.h>

ssize_t env_read(int fd, void *data, size_t size);
ssize_t env_write(int fd, const void *data, size_t size);
int env_shutdown(int fd, int how);
int env_setsockopt(int fd, int level, int option, const void *value, socklen_t size);
long reference_receive(void *state);
unsigned reference_pump(void *state);
