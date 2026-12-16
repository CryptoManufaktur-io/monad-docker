# monad-docker

Docker compose for a Monad full node. **Test branch**: the goal is to find out how close a containerised node gets to the
bare-metal install from the [Monad docs](https://docs.monad.xyz/node-ops/full-node-installation).

## Quick start

```bash
./ethd up        # first run does everything below, later runs just start the node
./ethd status
./ethd down      # stops the node and hands the host back
```

`./ethd up` creates `.env` from `default.env` if it is missing. Review `NODE_NAME` and `TRIEDB_*` first if you can.

On the first run, `up` does, in order:

1. **host-init** (privileged one-shot): reserves 2 GiB of 2 MiB hugepages (the package reserves more than 0.16.7 uses, see `default.env`), raises the UDP socket buffer sysctls, creates a loop-backed TrieDB block device (see below).
2. **prepare**: generates the keystore password and the secp/bls keys, builds `node.toml` from the Monad bucket template
   and signs the name record with your public IP, formats TrieDB with `monad-mpt`, downloads and imports the latest
   mainnet snapshot, fetches a forkpoint.
3. **bft**, **execution**, **rpc**, **otelcol**, **cruft**: the same processes and flags as the systemd units.

Everything runs with host networking, so the host firewall applies as on bare metal: allow 8000/tcp and 8001/udp
inbound for peer discovery.

## The TrieDB device

Monad accepts a raw block device for TrieDB, and refuses files and directories. The docs do not mention containers
either way: a container can use a block device, and what matters is how that device is provided.

| `TRIEDB_MODE` | What happens |
|---|---|
| `loop` (default) | An image file in the `triedb-img` Docker volume is attached with `losetup --direct-io=on --sector-size 512`. The resulting `/dev/loopN` gets a device node at `/dev/monad/triedb`, which the containers open through a bind mount (`/hostdev/triedb`). |
| `device` | A real, blank, unmounted block device or partition (`TRIEDB_DEVICE`) is passed through. It is only formatted if it carries no filesystem/RAID signature. |

Loop mode changes nothing on the host's configuration: no partitions, no udev rules, no mounts, no packages. It does
change *runtime kernel state*, and `./ethd down` puts it back:

| Runtime state | Set by `up` | Restored by `down` |
|---|---|---|
| loop device | attached to the image | detached |
| `/dev/monad/triedb` node | created (mode 0666, as in the install guide's udev rule) | removed |
| hugepages | 2 GiB reserved | previous count restored |
| `net.core.{r,w}mem_{max,default}` | raised to 62500000 if lower | previous values restored |

A reboot clears all of it too, and nothing needs to be run by hand afterwards: `host-init` stays up as a container with
`restart: unless-stopped`, so Docker re-runs it at boot (hugepages, sysctls, loop device, device node) and the Monad services,
which wait for the device, start behind it. `KEEP_HOST_STATE=true` skips the restore on `down`.

## Disk size and growing it

The image is a fixed size, `TRIEDB_SIZE_GB` (default 1788 GiB, about the size of a 2 TB NVMe partition), created and
`fallocate`d on the first run. It is **not** dynamic: TrieDB lays its chunk table out over the capacity it was formatted with, so it
never uses more than that. When it fills, the node stops making progress; see the `Used %` in `monad-mpt --storage ...`.
TrieDB keeps a window of history that it trims to stay within capacity, so a smaller image holds less history rather than failing.

To grow it later (data is kept):

```bash
# 1. raise TRIEDB_SIZE_GB in .env (the Docker root needs that much free space)
./ethd down
./ethd grow    # extends the image, losetup -c, monad-mpt --grow
./ethd up
```

Images never shrink. For `TRIEDB_MODE=device`, extend the device yourself and run `monad-mpt --storage <dev> --grow` with the node stopped.

Why the loop device is a fair stand-in: `LOOP_DIRECT_IO=true` keeps the host page cache out of the path, so the
extra layers are the loop driver and the host filesystem, which is what a comparison with bare metal measures.
`up` refuses to start if the kernel did not enable direct I/O on the loop device.

## Container runtime requirements

- `seccomp=unconfined`: Docker's default profile blocks `io_uring_setup`, which Monad uses.
- `memlock` unlimited and `IPC_LOCK` for the hugepage mappings.
- `cpuset` per service plus SQPOLL threads pinned to the first CPU of that set, like `AllowedCPUs`/`CPUAffinity` in the units.
  `./ethd up` plans the split once from the host topology (one thread per physical core, core 0 left to the OS)
  and writes it to `.env`; edit `EXEC_CPUS`, `BFT_CPUS`, `RPC_CPUS` to change it.
- `restart: always` on the three Monad processes, as in the `Restart=always` systemd overrides.

## Benchmarking

`./ethd bench` (node stopped) runs the same fio matrix against a scratch image, once as a plain file on the Docker
volume's filesystem and once through a loop device on that same file: 4k random read/write at QD32, 4k random read at
QD1, a 70/30 mix, 1M sequential read, all `O_DIRECT` with io_uring. It never touches the node's TrieDB. Results land in
the `monad-home` volume under `bench-results/`.

The snapshot import time is recorded in `/home/monad/.docker-state/restore-timings.json` and shown by `./ethd status`.
It is a real TrieDB write workload, so it is a good number to compare across hosts.

## Backups

The generated keys and keystore password live in the `monad-home` volume (`/home/monad/backup`,
`/home/monad/.keystore-password`). They define the node identity: copy them somewhere safe. `./ethd terminate`
deletes the volumes.

## Other commands

- `./ethd check-sync`: compare the local node with a public RPC.
- `./ethd cmd --profile tools run --rm cli monad-mpt --storage /hostdev/triedb`: shell/tools with the node's volume and device (node must be up).
- `./ethd release`: hand back host state without stopping anything else.
- Upgrade: change `MONAD_VERSION` in `.env`, `./ethd update`, `./ethd up`.

## Version

Monad Docker uses a semver scheme.

This is monad-docker v2.0.0-test
