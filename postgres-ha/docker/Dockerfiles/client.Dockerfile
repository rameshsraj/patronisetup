# Application client for the Docker tests: connects to the cluster only through the VIP,
# like a real application. Contains the PostgreSQL client and test tools.
FROM rockylinux/rockylinux:9

ARG PG_VERSION=17
RUN dnf -y install "https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-$(uname -m)/pgdg-redhat-repo-latest.noarch.rpm" \
 && dnf -qy module disable postgresql \
 && dnf -y install "postgresql${PG_VERSION}" openssl iproute procps-ng python3 \
 && dnf clean all \
 && ln -s "/usr/pgsql-${PG_VERSION}/bin/psql" /usr/local/bin/psql \
 && ln -s "/usr/pgsql-${PG_VERSION}/bin/pgbench" /usr/local/bin/pgbench

CMD ["sleep", "infinity"]
