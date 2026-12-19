# App Review host

A container that gives Apple's reviewers something to connect to: OpenSSH, mosh-server and
Zellij, one user `review` with a password and no root. It is not the test server in
`docker/`: there are no committed keys, host keys are made when the image is built, and the
password lives only in a file next to `compose.yml` on the server (`password`, ignored by git).

Ports: SSH on **2222/tcp**, Mosh on **60001–60010/udp**. A wrapper keeps `mosh-server`
inside that range, so the app needs no port setting.

## Start

On the server, with this folder copied there:

```sh
python3 -c 'import secrets; print(secrets.token_urlsafe(18))' > password
chmod 600 password
docker compose up -d --build
```

Put the host, port 2222, user `review` and the password in the App Review notes in App Store
Connect. Never put them in the repo.

## Stop

Take it down once a review is through, and start it again for the next one:

```sh
docker compose down
```

The container is limited to 512 MB, 256 processes and one CPU, has no extra capabilities and
cannot gain privileges. Forwarding is off in sshd.
