# Simulated cluster server: Rocky Linux 9 with systemd (PID 1) and sshd - nothing else of the
# cluster is pre-installed; prod_scripts/deploy.sh installs everything over SSH.
# A login user with passwordless sudo (like a hardened production server without root SSH) is
# created WITHOUT a password; simulate.sh sets a random password at runtime.
FROM rockylinux/rockylinux:9

ARG SSH_USER=pgadmin
RUN dnf -y install systemd openssh-server sudo iproute procps-ng hostname tar gzip findutils which \
        openssl iputils util-linux nftables python3 \
 && dnf clean all \
 && systemctl mask systemd-logind.service getty.target console-getty.service \
        systemd-remount-fs.service dev-hugepages.mount sys-fs-fuse-connections.mount \
 && systemctl enable sshd.service \
 && systemctl set-default multi-user.target \
 && useradd -m -s /bin/bash "$SSH_USER" \
 && printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$SSH_USER" > /etc/sudoers.d/90-pgha-sim \
 && chmod 0440 /etc/sudoers.d/90-pgha-sim

STOPSIGNAL SIGRTMIN+3
CMD ["/usr/sbin/init"]
