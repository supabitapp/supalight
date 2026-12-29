#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <libmnl/libmnl.h>
#include <linux/if_link.h>
#include <linux/rtnetlink.h>
#include <linux/veth.h>
#include <net/if.h>
#include <net/route.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>
#include "tasks.h"

static int join_container(const char *id) {
    if (!hex_id(id)) return -1;
    char path[256];
    snprintf(path, sizeof(path), "/run/docker/containerd/daemon/io.containerd.runtime.v2.task/moby/%s/init.pid", id);
    FILE *pidfile = fopen(path, "re");
    if (!pidfile) return -1;
    int pid = 0;
    int parsed = fscanf(pidfile, "%d", &pid);
    fclose(pidfile);
    if (parsed != 1 || pid < 2) return -1;
    snprintf(path, sizeof(path), "/proc/%d/ns/net", pid);
    int netns = open(path, O_RDONLY | O_CLOEXEC);
    if (netns < 0) return -1;
    snprintf(path, sizeof(path), "/proc/%d/cgroup", pid);
    FILE *group = fopen(path, "re");
    char membership[128] = {0}, expected[128];
    snprintf(expected, sizeof(expected), "0::/docker/%s\n", id);
    struct stat target, host;
    int result = -1;
    if (group && fgets(membership, sizeof(membership), group) && !strcmp(membership, expected) &&
        !fstat(netns, &target) && !stat("/proc/self/ns/net", &host) && target.st_ino != host.st_ino)
        result = setns(netns, CLONE_NEWNET);
    if (group) fclose(group);
    close(netns);
    return result;
}

static int attach_veth(struct mnl_socket *link, unsigned bridge, int netns) {
    char message[4096];
    unsigned first = getpid() % 125;
    for (unsigned attempt = 0; attempt < 125; ++attempt) {
        int address = 2 + (first + attempt) % 125;
        char name[IFNAMSIZ];
        snprintf(name, sizeof(name), "sltask%d", address);
        struct nlmsghdr *header = mnl_nlmsg_put_header(message);
        header->nlmsg_type = RTM_NEWLINK;
        header->nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE | NLM_F_EXCL;
        header->nlmsg_seq = attempt + 1;
        struct ifinfomsg *iface = mnl_nlmsg_put_extra_header(header, sizeof(*iface));
        iface->ifi_change = iface->ifi_flags = IFF_UP;
        mnl_attr_put_strz(header, IFLA_IFNAME, name);
        mnl_attr_put_u32(header, IFLA_MASTER, bridge);
        struct nlattr *info = mnl_attr_nest_start(header, IFLA_LINKINFO);
        mnl_attr_put_strz(header, IFLA_INFO_KIND, "veth");
        struct nlattr *data = mnl_attr_nest_start(header, IFLA_INFO_DATA);
        struct nlattr *peer = mnl_attr_nest_start(header, VETH_INFO_PEER);
        mnl_nlmsg_put_extra_header(header, sizeof(*iface));
        mnl_attr_put_strz(header, IFLA_IFNAME, "eth0");
        mnl_attr_put_u32(header, IFLA_NET_NS_FD, netns);
        mnl_attr_nest_end(header, peer);
        mnl_attr_nest_end(header, data);
        mnl_attr_nest_end(header, info);
        if (mnl_socket_sendto(link, header, header->nlmsg_len) < 0) return -1;
        ssize_t bytes = mnl_socket_recvfrom(link, message, sizeof(message));
        if (bytes <= 0) return -1;
        if (mnl_cb_run(message, bytes, attempt + 1, mnl_socket_get_portid(link), NULL, NULL) == MNL_CB_STOP)
            return address;
        if (errno != EEXIST) return -1;
    }
    return -1;
}

static struct sockaddr ipv4(uint32_t address) {
    struct sockaddr_in ip = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(address)};
    struct sockaddr result;
    memcpy(&result, &ip, sizeof(result));
    return result;
}

static int configure(int fd, int address) {
    struct ifreq iface = {.ifr_name = "lo", .ifr_flags = IFF_UP};
    if (ioctl(fd, SIOCSIFFLAGS, &iface)) return -1;
    strcpy(iface.ifr_name, "eth0");
    iface.ifr_addr = ipv4(0xc0000200 + address);
    if (ioctl(fd, SIOCSIFADDR, &iface)) return -1;
    iface.ifr_netmask = ipv4(0xffffff80);
    if (ioctl(fd, SIOCSIFNETMASK, &iface)) return -1;
    iface.ifr_flags = IFF_UP;
    if (ioctl(fd, SIOCSIFFLAGS, &iface)) return -1;
    struct rtentry route = {.rt_gateway = ipv4(0xc0000201), .rt_dst = ipv4(0),
                            .rt_genmask = ipv4(0), .rt_flags = RTF_UP | RTF_GATEWAY};
    return ioctl(fd, SIOCADDRT, &route);
}

int task_network(const char *mode) {
    if (!strcmp(mode, "none")) return 0;
    if (!strncmp(mode, "container:", 10)) return join_container(mode + 10);
    if (strcmp(mode, "bridge")) return -1;
    if (access("/run/task-bridge.ready", F_OK) && system("/sbin/task-bridge")) return -1;
    unsigned bridge = if_nametoindex("br-sltask");
    struct mnl_socket *link = mnl_socket_open2(NETLINK_ROUTE, SOCK_CLOEXEC);
    if (!bridge || !link || mnl_socket_bind(link, 0, MNL_SOCKET_AUTOPID) || unshare(CLONE_NEWNET)) return -1;
    int netns = open("/proc/self/ns/net", O_RDONLY | O_CLOEXEC);
    int address = netns >= 0 ? attach_veth(link, bridge, netns) : -1;
    mnl_socket_close(link);
    close(netns);
    if (address < 0) return -1;
    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    int result = configure(fd, address);
    close(fd);
    return result;
}
