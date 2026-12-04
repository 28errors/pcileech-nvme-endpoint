# Host-side validation

The endpoint is a standard NVMe controller. No custom driver is required on
the host; the in-tree `nvme` driver binds and the usual tools work.

## Enumerate

```bash
lspci -nnvv | grep -A20 010802
sudo nvme list
```

Expected: class `010802`, vendor/device `2646:5017`, and one namespace.

## Identify and logs

```bash
sudo nvme id-ctrl /dev/nvme0n1
sudo nvme id-ns   /dev/nvme0n1
sudo nvme smart-log /dev/nvme0n1
sudo nvme error-log /dev/nvme0n1
sudo nvme get-feature /dev/nvme0n1 -f 7
```

`id-ctrl` should show the reference model and firmware strings, with the
synthetic serial and NQN from `rtl/rom/id_ctrl.mem`. `id-ns` should show 256
sectors (128 KiB).

## Block I/O

```bash
# single-sector round trip
sudo dd if=/dev/urandom of=/dev/nvme0n1 bs=512 count=1 conv=fsync
sudo dd if=/dev/nvme0n1 of=/tmp/one.bin bs=512 count=1

# multi-page PRP-list exercise
sudo fio --name=r --rw=read --bs=4k --size=64k --filename=/dev/nvme0n1
```

The 64 KiB read spans 16 pages and uses PRP2 as a list pointer. A 4 KiB write
uses a single page. A 12 KiB transfer uses a multi-page list.

## Expected limits

- Namespace: 256 sectors, 128 KiB. LBA 255 is the last valid sector.
- One I/O queue pair.
- One outstanding host-memory read.
- Writes beyond the namespace return an I/O error; they do not alias.

## Reset

```bash
sudo nvme reset /dev/nvme0n1
```

The controller should return to a working state and re-enumerate on the next
rescan.
