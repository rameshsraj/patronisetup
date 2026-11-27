# Simulated administration server: runs configure.sh and deploy.sh and reaches the seven
# cluster servers over SSH only (no docker access to them).
FROM rockylinux/rockylinux:9

RUN dnf -y install openssh-clients openssl tar gzip findutils which procps-ng iproute \
        python3 python3-pip \
 && dnf clean all

CMD ["sleep", "infinity"]
