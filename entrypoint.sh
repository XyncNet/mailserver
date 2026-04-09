#!/usr/bin/env bash
set -euo pipefail

MAIL_DOMAIN="${MAIL_DOMAIN:?MAIL_DOMAIN is required, e.g. xync.net}"
MAIL_HOSTNAME="${MAIL_HOSTNAME:?MAIL_HOSTNAME is required, e.g. mail.xync.net}"
DKIM_SELECTOR="${DKIM_SELECTOR:-default}"
MAIL_PUBLIC_IP="${MAIL_PUBLIC_IP:-}"
MAIL_DATA_DIR="${MAIL_DATA_DIR:-/data}"
TLS_CERT_FILE="${TLS_CERT_FILE:-}"
TLS_KEY_FILE="${TLS_KEY_FILE:-}"

key_root="${MAIL_DATA_DIR}/opendkim/keys/${MAIL_DOMAIN}"
private_key="${key_root}/${DKIM_SELECTOR}.private"
public_key="${key_root}/${DKIM_SELECTOR}.txt"
signing_key_name="${DKIM_SELECTOR}._domainkey.${MAIL_DOMAIN}"

write_mailutils_conf() {
  cat >/etc/mailutils.conf <<EOF
program mail {
  address {
    email-domain ${MAIL_DOMAIN};
  };
};
EOF
}

write_mail_wrapper() {
  cat >/usr/local/bin/mail <<EOF
#!/usr/bin/env bash
set -euo pipefail

real_mail="/usr/bin/mail.mailutils"
target_domain="${MAIL_DOMAIN}"

args=()
return_addr=""
has_from_header=0

build_display_name() {
  local addr local_part base part result=""
  addr="\$1"
  local_part="\${addr%@*}"
  base="\${local_part%%+*}"
  base="\${base//./ }"
  base="\${base//_/ }"
  base="\${base//-/ }"

  for part in \$base; do
    part="\${part,,}"
    result+="\${result:+ }\${part^}"
  done

  if [[ -z "\$result" ]]; then
    result="\$local_part"
  fi

  printf '%s' "\$result"
}

while ((\$#)); do
  case "\$1" in
    -r)
      if ((\$# < 2)); then
        exec "\$real_mail" "\${args[@]}" "\$@"
      fi
      return_addr="\$2"
      args+=("\$1" "\$2")
      shift 2
      ;;
    --return-address=*)
      return_addr="\${1#*=}"
      args+=("\$1")
      shift
      ;;
    --return-address)
      if ((\$# < 2)); then
        exec "\$real_mail" "\${args[@]}" "\$@"
      fi
      return_addr="\$2"
      args+=("\$1" "\$2")
      shift 2
      ;;
    -a)
      if ((\$# < 2)); then
        exec "\$real_mail" "\${args[@]}" "\$@"
      fi
      if [[ "\${2,,}" == from:* ]]; then
        has_from_header=1
      fi
      args+=("\$1" "\$2")
      shift 2
      ;;
    --append=*)
      if [[ "\${1#*=}" =~ ^[Ff][Rr][Oo][Mm]: ]]; then
        has_from_header=1
      fi
      args+=("\$1")
      shift
      ;;
    --append)
      if ((\$# < 2)); then
        exec "\$real_mail" "\${args[@]}" "\$@"
      fi
      if [[ "\${2,,}" == from:* ]]; then
        has_from_header=1
      fi
      args+=("\$1" "\$2")
      shift 2
      ;;
    *)
      args+=("\$1")
      shift
      ;;
  esac
done

if [[ -n "\$return_addr" && "\$return_addr" == *@\$target_domain && \$has_from_header -eq 0 ]]; then
  display_name="\$(build_display_name "\$return_addr")"
  args+=(-a "From: \${display_name} <\$return_addr>")
fi

exec "\$real_mail" "\${args[@]}"
EOF

  chmod 755 /usr/local/bin/mail
}

ensure_key_material() {
  mkdir -p "${key_root}"

  if [[ ! -f "${private_key}" ]]; then
    echo "Generating DKIM key for ${MAIL_DOMAIN} (${DKIM_SELECTOR})"
    opendkim-genkey -D "${key_root}" -d "${MAIL_DOMAIN}" -s "${DKIM_SELECTOR}"
  fi

  chown -R opendkim:opendkim "${MAIL_DATA_DIR}/opendkim"
  chmod 700 "${key_root}"
  chmod 600 "${private_key}"
}

write_opendkim_config() {
  mkdir -p /etc/opendkim

  cat >/etc/opendkim.conf <<EOF
Syslog                  yes
SyslogSuccess           yes
LogWhy                  yes
AutoRestart             yes
Canonicalization        relaxed/simple
Mode                    sv
SubDomains              no
OversignHeaders         From
UserID                  opendkim
UMask                   007
KeyTable                file:/etc/opendkim/key.table
SigningTable            refile:/etc/opendkim/signing.table
ExternalIgnoreList      refile:/etc/opendkim/trusted.hosts
InternalHosts           refile:/etc/opendkim/trusted.hosts
Socket                  local:/var/spool/postfix/run/opendkim/opendkim.sock
PidFile                 /run/opendkim/opendkim.pid
TrustAnchorFile         /usr/share/dns/root.key
EOF

  cat >/etc/opendkim/key.table <<EOF
${signing_key_name} ${MAIL_DOMAIN}:${DKIM_SELECTOR}:${private_key}
EOF

  cat >/etc/opendkim/signing.table <<EOF
*@${MAIL_DOMAIN} ${signing_key_name}
EOF

  cat >/etc/opendkim/trusted.hosts <<EOF
127.0.0.1
::1
localhost
${MAIL_HOSTNAME}
${MAIL_DOMAIN}
EOF

  if [[ -n "${MAIL_PUBLIC_IP}" ]]; then
    printf '%s\n' "${MAIL_PUBLIC_IP}" >>/etc/opendkim/trusted.hosts
  fi
}

configure_postfix() {
  echo "${MAIL_DOMAIN}" >/etc/mailname

  postconf -e "myhostname = ${MAIL_HOSTNAME}"
  postconf -e "mydomain = ${MAIL_DOMAIN}"
  postconf -e 'myorigin = /etc/mailname'
  postconf -e "mydestination = \$myhostname, ${MAIL_DOMAIN}, localhost"
  postconf -e 'mynetworks = 127.0.0.0/8'
  postconf -e 'inet_interfaces = all'
  postconf -e 'inet_protocols = ipv4'
  postconf -e 'append_dot_mydomain = no'
  postconf -e 'home_mailbox = Maildir/'
  postconf -e 'mailbox_size_limit = 0'
  postconf -e 'recipient_delimiter = +'
  postconf -e 'readme_directory = no'
  postconf -e 'compatibility_level = 3.6'
  postconf -e 'smtpd_banner = $myhostname ESMTP $mail_name'
  postconf -e 'smtpd_relay_restrictions = permit_mynetworks permit_sasl_authenticated defer_unauth_destination'
  postconf -e 'smtp_tls_security_level = may'
  postconf -e 'smtp_tls_CApath = /etc/ssl/certs'
  postconf -e 'smtp_tls_session_cache_database = btree:${data_directory}/smtp_scache'
  postconf -e 'milter_protocol = 6'
  postconf -e 'milter_default_action = accept'
  postconf -e 'smtpd_milters = unix:/run/opendkim/opendkim.sock'
  postconf -e 'non_smtpd_milters = unix:/run/opendkim/opendkim.sock'

  if [[ -n "${TLS_CERT_FILE}" && -n "${TLS_KEY_FILE}" ]]; then
    postconf -e "smtpd_tls_cert_file = ${TLS_CERT_FILE}"
    postconf -e "smtpd_tls_key_file = ${TLS_KEY_FILE}"
    postconf -e 'smtpd_tls_security_level = may'
  elif [[ -f /etc/ssl/certs/ssl-cert-snakeoil.pem && -f /etc/ssl/private/ssl-cert-snakeoil.key ]]; then
    postconf -e 'smtpd_tls_cert_file = /etc/ssl/certs/ssl-cert-snakeoil.pem'
    postconf -e 'smtpd_tls_key_file = /etc/ssl/private/ssl-cert-snakeoil.key'
    postconf -e 'smtpd_tls_security_level = may'
  fi
}

prepare_runtime() {
  mkdir -p /run/opendkim /var/spool/postfix/run/opendkim
  chown opendkim:opendkim /run/opendkim /var/spool/postfix/run/opendkim
  chmod 750 /run/opendkim /var/spool/postfix/run/opendkim
  rm -f /var/spool/postfix/run/opendkim/opendkim.sock
  touch /var/log/mail.log
}

start_services() {
  rsyslogd
  tail -F /var/log/mail.log &
  opendkim -x /etc/opendkim.conf
  exec postfix start-fg
}

write_mailutils_conf
write_mail_wrapper
ensure_key_material
write_opendkim_config
configure_postfix
prepare_runtime
start_services
