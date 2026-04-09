FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN echo "postfix postfix/mailname string localhost" | debconf-set-selections \
    && echo "postfix postfix/main_mailer_type string Internet Site" | debconf-set-selections \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        bash \
        ca-certificates \
        mailutils \
        opendkim \
        opendkim-tools \
        postfix \
        rsyslog \
        ssl-cert \
    && rm -rf /var/lib/apt/lists/*

RUN usermod -a -G opendkim postfix

COPY entrypoint.sh /usr/local/sbin/entrypoint.sh

RUN chmod 755 /usr/local/sbin/entrypoint.sh

VOLUME ["/data"]

ENTRYPOINT ["/usr/local/sbin/entrypoint.sh"]
