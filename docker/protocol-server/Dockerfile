FROM alpine:3.22.5

RUN apk add --no-cache openssh openssl vsftpd \
    && mkdir -p /run/sshd /srv/sftp/data /var/empty /etc/ssl/private \
    && openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
       -subj "/CN=localhost" \
       -keyout /etc/ssl/private/ftpmount.key \
       -out /etc/ssl/certs/ftpmount.crt

COPY vsftpd-explicit.conf /etc/vsftpd/vsftpd-explicit.conf
COPY vsftpd-implicit.conf /etc/vsftpd/vsftpd-implicit.conf
COPY sshd_config /etc/ssh/sshd_config_ftpmount
COPY entrypoint.sh /usr/local/bin/ftpmount-server

RUN chmod 0755 /usr/local/bin/ftpmount-server

EXPOSE 21 22 990 30000-30009 30100-30109
ENTRYPOINT ["/usr/local/bin/ftpmount-server"]
