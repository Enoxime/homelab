# Compass

Compass is the DMZ gateway server. It exposes selected services to the Internet
through [Pangolin](https://docs.pangolin.net/), with
[Gerbil](https://github.com/fosrl/gerbil) handling tunnel connectivity and
[Traefik](https://traefik.io/) acting as the reverse proxy. Incoming traffic is
filtered by [CrowdSec](https://www.crowdsec.net/) before reaching Pangolin
routes.

This is a public-facing machine, so it is hardened by default. SSH is only
reachable over WireGuard, the host firewall defaults to drop, and services run
as a rootless Podman user managed by systemd quadlets.

The OS of choice is [Flatcar](https://www.flatcar.org/). Like the bootstrap
server, it is an immutable OS that updates itself automatically and is
configured with a Butane file that is transpiled into an Ignition file. The full
server configuration is declared in
[`flatcar/compass.butane.yaml.j2`](../flatcar/compass.butane.yaml.j2).

## Components

- **Pangolin**: dashboard and control plane, served at `dash.<domain>`.
- **Gerbil**: Pangolin tunnel component, paired with the Pangolin API.
- **Traefik**: reverse proxy and TLS termination. Certificates are issued with
  Let's Encrypt using a Cloudflare DNS challenge.
- **CrowdSec**: reads Traefik access logs and provides a bouncer plugin for
  Traefik. The WireGuard admin subnet is whitelisted.
- **GeoIP update**: downloads GeoLite2 Country and ASN databases used by
  Pangolin geo-blocking, then restarts Pangolin only when the databases change.
- **Monitoring**: rootless `node-exporter` and `podman-exporter` expose metrics
  on the monitoring network.
- **Backup**: a daily `restic` backup pushes `/home/compass/config` to a Garage
  S3 bucket through a dedicated WireGuard tunnel (`wg-backup`). Pangolin is
  stopped briefly during the backup to get a consistent SQLite snapshot.

> [!IMPORTANT]
> SSH listens only on the WireGuard address (`wg0`). Make sure the WireGuard
> tunnel is available before relying on remote access.

- [Butane to ignition](#butane-to-ignition)
- [Start Flatcar on Compass](#start-flatcar-on-compass)
- [Start the ignition file server](#start-the-ignition-file-server)
- [Download the ignition file and install the system](#download-the-ignition-file-and-install-the-system)
- [After installation](#after-installation)

## Butane to ignition

Once the Butane file is ready to be used, I use an Ansible playbook to
transform it. See the
[documentation on the role](../ansible/roles/flatcar/tasks/README.md).
Run [prepare_infra.yaml](../ansible/prepare_infra.yaml).

```bash
ansible-playbook \
  --vault-password-file=/PATH_TO_SECRET_FILE/secret \
  --extra-vars=@/PATH_TO_VARIABLES_FILE/variables.yaml \
  --extra-vars=ansible_user=$(whoami) \
  --limit compass \
  --inventory hosts.yaml \
  --tags flatcar_butane \
  prepare_infra.yaml
```

## Start Flatcar on Compass

Go to the [Flatcar](https://www.flatcar.org/) website, download an image and
upload it to a USB key. Once done, start the Compass server from the USB key.

## Start the ignition file server

Now we need to share the Ignition file with the Compass server. The simple way
is to share the file via another USB key or to start an NGINX server to
retrieve the file.

```bash
# Go to the folder that contains the Ignition file
cd flatcar

# Get the IP of the NGINX server
ip a

# Start the NGINX server
podman run \
  --interactive \
  --tty \
  --rm \
  --name deploy_flatcar \
  --volume ./:/usr/share/nginx/html:ro \
  --publish 8080:80 \
  docker.io/nginx
```

## Download the ignition file and install the system

On the Compass server, download the Ignition file, then start the installation.

```bash
# Download the Ignition file
curl http://IP_OF_THE_NGINX_SERVER:8080/compass.ignition.json \
  --output /tmp/compass.ignition.json

# Install Flatcar
sudo flatcar-install \
  -d /dev/DISK_WHERE_TO_INSTALL_FLATCAR \
  -C stable \
  -i /tmp/compass.ignition.json

# Reboot and remove the USB key
sudo reboot
```

## After installation

The Ignition configuration provisions the full system: users, network, firewall
rules, WireGuard, and the rootless Podman quadlets. No extra Ansible setup step
is required.

On first boot, the `compass` user manager starts automatically because lingering
is enabled. The GeoIP update service downloads the MaxMind GeoLite2 databases,
then the `pangolin` pod starts Pangolin, Gerbil, and Traefik. CrowdSec and the
Prometheus exporters are also started as rootless containers.

The main endpoints and ports declared in the configuration are:

- `80/tcp`, `443/tcp`, and `443/udp` for HTTP/HTTPS (Traefik)
- `51820/udp` and `21820/udp` for Pangolin/Gerbil tunnels
- `51851/udp` for the administrative WireGuard (`wg0`)
- `9100/tcp` and `9882/tcp` for Prometheus exporters on the monitoring network

For the exact configuration, refer to
[`flatcar/compass.butane.yaml.j2`](../flatcar/compass.butane.yaml.j2).

## Backup

The `compass-backup.timer` runs daily and executes
`/home/compass/.local/bin/compass-backup` as the `compass` user. The script
stops the Pangolin pod (so the SQLite DB is consistent), runs `restic backup`
for `/home/compass/config` (excluding GeoIP DBs and Traefik logs), restarts the
stack, then prunes old snapshots.

Backups go to Garage S3 over HTTPS through a dedicated WireGuard tunnel
(`wg-backup`, compass -> OPNsense -> k8s00 Gateway). This keeps the admin `wg0`
tunnel and the monitoring network separate from backup traffic.

Required Ansible secrets/variables (in the Ansible Vault `ansible/secrets.yaml`
and the variables file used with `--extra-vars`):

- `compass.backup.s3_bucket`
- `compass.backup.restic_password`
- `compass.backup.s3_access_key_id`
- `compass.backup.s3_secret_access_key`
- `compass.wireguard_backup.private_key`
- `compass.wireguard_backup.peer_public_key`
- `compass.wireguard_backup.preshared_key`
- `compass.wireguard_backup.endpoint` (OPNsense WG endpoint, e.g. `[<dmz-gw-ip>]:<port>`)
- `compass.wireguard_backup.address` (compass tunnel address, `/128`)
- `compass.wireguard_backup.garage_s3_ip` (Gateway LB IPv6, `/128` used in AllowedIPs/route)

One-time setup:

```bash
# On a trusted machine / admin session: create a dedicated Garage key + bucket
kubectl exec --stdin --tty -n garage garage-0 -- ./garage key create compass
kubectl exec --stdin --tty -n garage garage-0 -- ./garage bucket create compass-backup
kubectl exec --stdin --tty -n garage garage-0 -- ./garage bucket allow \
  compass-backup --read --write --key compass

# On compass (after first boot / after secrets are in place): initialize the repo once
source ~/.config/backup/restic.env
podman run --rm --env-file ~/.config/backup/restic.env \
  --volume ~/.config/backup/homelab_root_ca.crt:/ca/homelab_root_ca.crt:ro,z \
  docker.io/restic/restic:latest -o s3.bucket-lookup=path init
```

Restore drill (test this):

```bash
source ~/.config/backup/restic.env
mkdir /tmp/compass-restore
podman run --rm --env-file ~/.config/backup/restic.env \
  --volume ~/.config/backup/homelab_root_ca.crt:/ca/homelab_root_ca.crt:ro,z \
  --volume /tmp/compass-restore:/restore:z \
  docker.io/restic/restic:latest -o s3.bucket-lookup=path restore latest --target /restore
```

> [!NOTE]
> The OPNsense side must allow only `compass.wireguard_backup.address/128` to
> `compass.wireguard_backup.garage_s3_ip/128` on TCP 443, and route that VIP via
> the k8s00 interface. Keep the Garage key scoped to the backup bucket only.
