# Throwaway MIT Kerberos KDC for testing auth/kerberos (non-root, port 8088). Realm CI.TEST, principal ci@CI.TEST,
# keytab at /keytab/ci.keytab.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
# hadolint ignore=DL3008
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends krb5-kdc krb5-admin-server \
    && rm -rf /var/lib/apt/lists/*
COPY kdc.conf /etc/krb5kdc/kdc.conf
COPY krb5.conf /etc/krb5.conf
RUN kdb5_util create -s -r CI.TEST -P throwaway-master-key \
    && kadmin.local -q 'addprinc -randkey ci@CI.TEST' \
    && mkdir /keytab && kadmin.local -q 'ktadd -k /keytab/ci.keytab ci@CI.TEST' \
    && chown -R 10001 /var/lib/krb5kdc /etc/krb5kdc /keytab
USER 10001
EXPOSE 8088
CMD ["krb5kdc", "-n"]
