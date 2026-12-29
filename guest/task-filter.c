#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <seccomp.h>
#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>

int main(void) {
    scmp_filter_ctx filter = seccomp_init(SCMP_ACT_ERRNO(EPERM));
    if (!filter) return 1;
    char name[128];
    unsigned count = 0;
    while (scanf("%127s", name) == 1) {
        int nr = seccomp_syscall_resolve_name(name);
        if (nr >= 0) {
            if (seccomp_rule_add(filter, SCMP_ACT_ALLOW, nr, 0)) return 1;
            ++count;
        }
    }
    if (count < 200) return 1;
    int families[] = {AF_UNIX, AF_INET, AF_INET6, AF_NETLINK};
    for (size_t i = 0; i < sizeof(families) / sizeof(*families); ++i)
        if (seccomp_rule_add(filter, SCMP_ACT_ALLOW, SCMP_SYS(socket), 1, SCMP_A0(SCMP_CMP_EQ, families[i]))) return 1;
    unsigned namespaces = CLONE_NEWCGROUP | CLONE_NEWIPC | CLONE_NEWNET | CLONE_NEWNS |
                          CLONE_NEWPID | CLONE_NEWUSER | CLONE_NEWUTS;
    if (seccomp_rule_add(filter, SCMP_ACT_ALLOW, SCMP_SYS(socketpair), 1, SCMP_A0(SCMP_CMP_EQ, AF_UNIX)) ||
        seccomp_rule_add(filter, SCMP_ACT_ALLOW, SCMP_SYS(clone), 1, SCMP_A0(SCMP_CMP_MASKED_EQ, namespaces, 0)) ||
        seccomp_rule_add(filter, SCMP_ACT_ERRNO(ENOSYS), SCMP_SYS(clone3), 0)) return 1;
    return seccomp_export_bpf(filter, STDOUT_FILENO) != 0;
}
