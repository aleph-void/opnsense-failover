# opnsense-failover

WAN-health-driven CARP failover for an OPNsense HA pair.

Out of the box, OPNsense CARP only fails over when the master dies or loses an
interface that carries a CARP VIP. If the master's WAN uplink goes down, or the
link stays up but the internet is unreachable, the master keeps every VIP and
blackholes traffic. `carp_wan_health.sh` closes that gap: it checks the node's
own internet reachability and demotes the node's CARP advertisements when it
fails, so the peer takes over.

This setup is aimed at pairs where each node has **its own** WAN uplink
(different ISPs or addresses) and only the internal networks are CARP VIPs.

## How it works

Monit runs the script on every poll. Each run:

1. **Checks reachability:**
   - ICMP: pings `1.1.1.1`, `8.8.8.8` and `9.9.9.9`.
   - HTTPS: requests the same three addresses with `curl`.

   Each check passes if any one target answers. The node is unhealthy if
   either check fails entirely. Targets are IP literals so that a DNS outage
   alone does not cause a failover.
2. **Demotes after 3 consecutive bad runs** by adding 240 to
   `net.inet.carp.demotion`, which raises the node's advertised skew on every
   VIP so the peer becomes master.
3. **Restores after 5 consecutive good runs** by subtracting exactly the amount
   it added. With preempt enabled, the original master takes its VIPs back.

The script is symmetric: install the same file on both nodes and each judges
only its own WAN.

| Situation | Result |
|---|---|
| Primary WAN unhealthy, secondary healthy | Primary demoted, secondary takes every VIP |
| Primary recovers | Demotion removed, primary preempts back |
| Both WANs unhealthy | Both demoted equally, no change |

State is kept in `/var/run/carp_wan_health/`, which is cleared at boot along
with the kernel's demotion counter.

### Timing

With a 30-second Monit polling interval:

- **Failover:** about 90 seconds (3 failing polls).
- **Failback:** about 2.5 minutes (5 good polls).

Change `FAIL_THRESHOLD`, `OK_THRESHOLD` or the Monit interval to tune this.

## Requirements

- An OPNsense HA pair with CARP VIPs on the internal networks.
- Preempt enabled (`net.inet.carp.preempt=1`, the OPNsense default; check
  that **Disable preempt** is off under System > High Availability >
  Settings).
- Monit enabled (Services > Monit > Settings).
- Each node able to reach the internet over its own WAN.

## Files

| File | Purpose |
|---|---|
| `carp_wan_health.sh` | Health check and demotion script, run by Monit |
| `monit-add-service.php` | Adds the Monit service through OPNsense's config model and sets the polling interval to 30 seconds |

## Install

Do every step on **both** nodes.

1. Copy the script into place:

   ```sh
   install -o root -g wheel -m 0755 carp_wan_health.sh /usr/local/sbin/carp_wan_health.sh
   ```

2. Dry run it. It reports what it would do without touching CARP and should
   exit 0 on a healthy node:

   ```sh
   env DRYRUN=1 sh /usr/local/sbin/carp_wan_health.sh; echo "exit=$?"
   ```

3. Add the Monit service, regenerate `monitrc`, syntax-check it and reload:

   ```sh
   php monit-add-service.php
   configctl template reload OPNsense/Monit
   configctl monit check
   configctl monit reload
   ```

   The helper does nothing if a service named `carp_wan_health` already
   exists. It attaches OPNsense's built-in `NonZeroStatus` test
   (`status != 0`, action alert).

4. Confirm Monit is running it:

   ```sh
   monit status carp_wan_health
   ```

   On a healthy node, expect `status OK` and `last exit value 0`.

### Installing through the GUI instead of step 3

Under Services > Monit > Settings:

- **Service Settings:** add a service.
  - Name: `carp_wan_health`
  - Type: Custom
  - Path: `/usr/local/sbin/carp_wan_health.sh`
  - Timeout: 60
  - Tests: `NonZeroStatus`
- **General Settings:** set Polling Interval to 30.

Equivalent `monitrc` stanza:

```
check program carp_wan_health with path "/usr/local/sbin/carp_wan_health.sh" timeout 60 seconds
   if status != 0 then alert
```

### HA config sync

If Monit is in the HA sync items, syncing from the primary copies the service
definition to the secondary. The script itself is **not** synced, so it must
be installed on the secondary before the sync; otherwise Monit there will
alert on a missing program.

## Operation

**Exit status:** 0 means healthy and not demoted. 1 means unhealthy, or
healthy but still counting good runs before restoring. A non-zero exit makes
Monit raise an alert.

**Logs:** state changes are logged to syslog with the tag `carp_wan_health`:

```sh
grep carp_wan_health /var/log/system/latest.log
```

**Current state:**

```sh
sysctl net.inet.carp.demotion           # 0 when not demoted
ifconfig | grep "carp:"                 # MASTER / BACKUP per VIP
ls /var/run/carp_wan_health/            # demoted, fails, oks counters
```

**Maintenance:** to suspend the check, for example while upgrading firmware or
working on a WAN link:

```sh
touch /usr/local/etc/carp_wan_health.disable
```

The next run removes any demotion the script applied and then does nothing
until the file is deleted. Delete it to resume.

## Configuration

Settings are at the top of `carp_wan_health.sh`:

| Variable | Default | Meaning |
|---|---|---|
| `PING_TARGETS` | `1.1.1.1 8.8.8.8 9.9.9.9` | ICMP targets; any one answering passes |
| `HTTP_TARGETS` | `https://` on the same three | HTTPS targets; any HTTP response passes |
| `FAIL_THRESHOLD` | 3 | Consecutive bad runs before demoting |
| `OK_THRESHOLD` | 5 | Consecutive good runs before restoring |
| `DEMOTE_BY` | 240 | Amount added to the demotion counter |
| `STATE_DIR` | `/var/run/carp_wan_health` | Counter and state files |
| `DISABLE_FILE` | `/usr/local/etc/carp_wan_health.disable` | Suspend switch |

## Caveats

- **Connections drop on failover.** When each node has its own ISP, the
  public source address changes, so existing NAT'd sessions break even with
  pfsync.
- **The demotion counter is additive.** Writing `net.inet.carp.demotion=N`
  adds N to the kernel counter rather than setting it, so the script records
  what it added and removes only that. Other demotion sources, such as an
  interface going down, are left alone.
- **No alert email by default.** If no Monit alert recipient is configured,
  failovers show only in syslog and on the Monit status page.
- **`DRYRUN` still updates the run counters.** A dry run does not touch CARP,
  but it does advance the `fails`/`oks` files in the state directory, so it can
  bring a real demotion or restore one poll closer.

## Testing a failover

This drops existing connections twice. On the primary, block its own
outbound ICMP and HTTPS to the three target addresses (for example with a
temporary floating rule), then watch:

```sh
monit status carp_wan_health
sysctl net.inet.carp.demotion
ifconfig | grep "carp:"
```

After about 90 seconds the primary should demote and the secondary should
show MASTER. Remove the block; after about 2.5 minutes the primary should
take the VIPs back and the counter should return to 0.
