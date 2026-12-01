FROM rockylinux/rockylinux:9
# Empty cluster host: only OS, systemd and SSH prerequisites. No database or HA software.
RUN dnf -y --setopt=gpgcheck=1 install systemd openssh-server openssh-clients sudo \
      iproute procps-ng hostname tar gzip findutils which openssl iputils util-linux \
      nftables python3 dnf-plugins-core \
 && dnf clean all \
 && systemctl mask systemd-logind.service getty.target console-getty.service \
      systemd-remount-fs.service dev-hugepages.mount sys-fs-fuse-connections.mount \
 && systemctl enable sshd.service \
 && systemctl set-default multi-user.target
COPY mirror.repo /etc/yum.repos.d/pgha-test-mirror.repo
STOPSIGNAL SIGRTMIN+3
CMD ["/usr/sbin/init"]