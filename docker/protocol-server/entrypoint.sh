#!/bin/sh
set -eu

server_user="${FTP_USER:-ftpuser}"
server_password="${FTP_PASSWORD:-ftppass}"

if ! id "$server_user" >/dev/null 2>&1; then
    adduser -D -h /data -s /bin/ash "$server_user"
fi
echo "$server_user:$server_password" | chpasswd
mkdir -p /srv/sftp/data
chown root:root /srv/sftp
chmod 0755 /srv/sftp
chown -R "$server_user:$server_user" /srv/sftp/data
printf 'hello from the FTP Mount development server\n' > /srv/sftp/data/fixture.txt
chown "$server_user:$server_user" /srv/sftp/data/fixture.txt

ssh-keygen -A >/dev/null
mkdir -p /etc/ssh/authorized_keys
if [ ! -f /tmp/ftpmount_test_key ]; then
    ssh-keygen -q -t ed25519 -N '' -f /tmp/ftpmount_test_key
fi
cp /tmp/ftpmount_test_key.pub "/etc/ssh/authorized_keys/$server_user"
chown "$server_user:$server_user" "/etc/ssh/authorized_keys/$server_user"
chmod 0600 "/etc/ssh/authorized_keys/$server_user"
/usr/sbin/vsftpd /etc/vsftpd/vsftpd-explicit.conf &
explicit_pid=$!
/usr/sbin/vsftpd /etc/vsftpd/vsftpd-implicit.conf &
implicit_pid=$!

cleanup() {
    kill "$explicit_pid" "$implicit_pid" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

/usr/sbin/sshd -D -e -f /etc/ssh/sshd_config_ftpmount &
sshd_pid=$!
wait "$sshd_pid"
