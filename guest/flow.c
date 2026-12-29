#include <linux/ip.h>
#include <linux/module.h>
#include <linux/netdevice.h>
#include <linux/netfilter.h>
#include <linux/netfilter_ipv4.h>
#include <linux/tcp.h>
#include <net/ip.h>

static unsigned int aggregate(void *priv, struct sk_buff *skb, const struct nf_hook_state *state)
{
    unsigned int mtu = READ_ONCE(state->out->mtu);
    unsigned int headers, mss;
    struct tcphdr *tcp;
    struct iphdr *ip;
    struct skb_shared_info *info;
    if (skb->len <= mtu || skb_shared(skb) || skb_cloned(skb) || skb_has_frag_list(skb) ||
        skb->encapsulation || skb_network_offset(skb) ||
        !netif_is_bridge_master(state->out) || strcmp(state->in->name, "eth0"))
        return NF_ACCEPT;
    info = skb_shinfo(skb);
    if (skb_is_gso(skb)) {
        if (!(info->gso_type & SKB_GSO_TCPV4) || skb->ip_summed != CHECKSUM_PARTIAL ||
            info->gso_type & (SKB_GSO_FRAGLIST | SKB_GSO_PARTIAL))
            return NF_ACCEPT;
    } else if (skb->ip_summed != CHECKSUM_UNNECESSARY) {
        return NF_ACCEPT;
    }
    ip = ip_hdr(skb);
    if (ip->protocol != IPPROTO_TCP || ip->ihl != 5 || ip_is_fragment(ip) ||
        ntohs(ip->tot_len) != skb->len || !pskb_may_pull(skb, sizeof(*ip) + sizeof(*tcp)))
        return NF_ACCEPT;
    tcp = (struct tcphdr *)(skb->data + sizeof(*ip));
    headers = sizeof(*ip) + tcp->doff * 4;
    if (tcp->doff < 5 || tcp->syn || tcp->rst || tcp->urg || tcp->cwr || tcp->fin || !tcp->ack ||
        headers >= mtu || (skb_is_gso(skb) && skb_shinfo(skb)->gso_size <= mtu - headers) ||
        !pskb_may_pull(skb, headers) || skb_checksum_setup(skb, true))
        return NF_ACCEPT;
    mss = mtu - headers;
    info = skb_shinfo(skb);
    info->gso_size = mss;
    info->gso_segs = DIV_ROUND_UP(skb->len - headers, mss);
    info->gso_type |= SKB_GSO_TCPV4;
    return NF_ACCEPT;
}

static const struct nf_hook_ops hook = {
    .hook = aggregate,
    .pf = NFPROTO_IPV4,
    .hooknum = NF_INET_FORWARD,
    .priority = NF_IP_PRI_LAST,
};

static int __init start(void)
{
    return nf_register_net_hook(&init_net, &hook);
}

static void __exit stop(void)
{
    nf_unregister_net_hook(&init_net, &hook);
}

module_init(start);
module_exit(stop);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Preserve verified large TCP receives on virtual bridge forwarding");
