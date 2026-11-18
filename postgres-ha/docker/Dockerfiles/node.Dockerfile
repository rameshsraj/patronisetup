# Rocky Linux 9 "server" for the Docker test environment.
# Contains ONLY what a minimal RHEL-family server provides plus systemd; PostgreSQL, Patroni,
# etcd, HAProxy and Keepalived are installed by the production scripts during deployment.
FROM rockylinux/rockylinux:9

RUN dnf -y install systemd iproute procps-ng hostname tar gzip findutils which openssl \
        iputils util-linux nftables python3 \
 && dnf clean all \
 && systemctl mask systemd-logind.service getty.target console-getty.service \
        systemd-remount-fs.service dev-hugepages.mount sys-fs-fuse-connections.mount \
 && systemctl set-default multi-user.target

STOPSIGNAL SIGRTMIN+3
CMD ["/usr/sbin/init"]
