# Storj STBB Docker Image

Minimal Docker image for running STBB (Storj hashstore analysis tool).

## Usage

### Basic STBB usage

```bash
docker run --rm bitctrlnl/storj-stbb --help
```
### Analyze a hashstore

Mount your Storj node data into the container:

```docker run --rm \
  -v /path/to/nodedata:/data:ro \
  bitctrlnl/storj-stbb \
  stat /data/storage/hashstore/<satellite>/s0
```

Example:
```
docker run --rm \
  -v /mnt/storj/node1:/data:ro \
  bitctrlnl/storj-stbb \
  stat /data/storage/hashstore/<satellite>/s0
```

## Helper script: check-hashstores.sh

This repository includes a helper script to automate analysis of all hashstores in a Storj node setup.

### Usage

Run the script on the host:

```
  check-hashstores.sh [--dry-run] [--force] [compose_file]
```

The script will:

- detect Storj containers
- optionally stop them safely
- run STBB analysis
- output reports per node
- restart containers afterwards

### Notes

Always mount node data as read-only (:ro)
Do not run analysis on a live node without understanding the impact

### Source

STBB project:
https://github.com/elek/stbb
