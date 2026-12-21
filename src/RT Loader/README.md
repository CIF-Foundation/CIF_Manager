# LabVIEW RT CIF launcher

Canonical sources for the IPK install live in this directory and are copied into
the package at build time via `Installers/cif_core_ipk.build.json`.

`launch_lvrt_cif.sh` starts a second `./lvrt` process as `lvuser` with a CIF-style INI as its LabVIEW RT config. The new lvrt PID is printed on stdout.

All lvrt processes read the same `lvrt.conf` (`/etc/natinst/share/lvrt.conf`). A per-process config is not possible: a local `lvrt.conf` by working directory, program link or hard link, the `-pref` option and `LVRT_PATH` were tested with lvrt 25.1.3 and have no effect.

The script has two methods:

| Method | When | Shared `lvrt.conf` |
|--------|------|--------------------|
| 1. Private mount namespace | Default | Not changed |
| 2. Overlay | Fallback: no mount namespace on the target, or `LVRT_CIF_METHOD=overlay` | Changed for the time of one lvrt start, then restored |

The `.conf` files reference version-neutral symlinks (`cif_manager_startup.rtexe`,
`cif_plugin_loader_startup.rtexe`) created by the IPK `postinst` script.

## Usage

```sh
./launch_lvrt_cif.sh <path-to-lvrt_cif.conf> <lvrt_argv_marker> [pidfile]
```

| Argument | Purpose |
|----------|---------|
| `lvrt_cif.conf` | CIF config INI (e.g. `lvrt_cif_manager.conf`, `lvrt_cif_pluginloader.conf`) |
| `lvrt_argv_marker` | Extra argv for `./lvrt` (visible in `ps`). Avoid quotes and shell metacharacters. |
| `pidfile` | Optional. Default: `/tmp/lvrt-cif-<pid>.pid` |

Example markers used in this project:

- Manager: `Default_LabVIEW_Manager`
- Plugin loader: `Default_LabVIEW`

## Launch chain

Typical startup on RT:

1. **`launch_rt.py`** — starts the manager via `launch_lvrt_cif.sh` and `lvrt_cif_manager.conf`.
2. **Manager LabVIEW VI** — System Exec starts the plugin loader via the same script and `lvrt_cif_pluginloader.conf`.

With method 1, the manager launch makes the namespace and the plugin-loader launch runs inside it. With method 2, both launches change `lvrt.conf` for a short time and restore it when finished.

## Fault that the design prevents

Found December 2026: after a boot, the primary lvrt (started by `nilvrt`) read `lvrt.conf` while the manager settings were in it and started a second manager. Result: two managers on port 15882, two `Default_LabVIEW` loaders, error -9034. The same can occur when the NI daemon starts the primary lvrt again at the moment of a launch.

## Method 1: private mount namespace (default)

The CIF runtimes get a private view of the `lvrt.conf` path. The shared file is not changed, so the primary lvrt never sees CIF settings.

**Manager launch** (root, from the `cifmanager` service):

| Step | What the script does | Why |
|------|----------------------|-----|
| 1 | Starts itself again in a new mount namespace (`unshare -m`) and makes all mounts private (default) or slave (`LVRT_CIF_MOUNTS=follow`). | Mount changes of the namespace stay in it. |
| 2 | Bind-mounts the CIF config (`lvrt_cif_manager.conf`) on top of `lvrt.conf`. | In this namespace, `lvrt.conf` is the manager config. |
| 3 | Starts `./lvrt` as `lvuser`. | The new lvrt and all its children are in the namespace. |
| 4 | Waits until the new lvrt has printed `Welcome to LabVIEW Real-Time` in its log, with a time limit (`LVRT_CIF_READ_TIMEOUT`, default 10 s). | lvrt prints this line after its last read of `lvrt.conf` (strace). |
| 5 | Bind-mounts the child config (`LVRT_CIF_CHILD_CONF`, default `lvrt_cif_pluginloader.conf` adjacent to the CIF config) on top of `lvrt.conf`. | From then on, `lvrt.conf` in this namespace is the loader config. |

**Plugin-loader launch** (`lvuser`, System Exec from the manager):

| Step | What the script does | Why |
|------|----------------------|-----|
| 1 | Finds a mount on `lvrt.conf` in its own namespace. | The caller is a child of the manager, so it is in the namespace of the manager. |
| 2 | Waits until `lvrt.conf` is equal to the requested CIF config (`cmp`), up to `LVRT_CIF_NS_WAIT` seconds (default 15). | Covers a loader launch that comes before step 5 of the manager launch. |
| 3 | Starts `./lvrt`. | No file is changed. No lock, no wait for the primary lvrt, no restore. |

Each manager start makes a new namespace. A namespace goes away when its last process stops.

A user namespace (`unshare -r`) is not used. lvrt gets its real-time rights from file capabilities (`getcap lvrt`), and they do not apply in a user namespace. Measured: a loader that was started that way had no RR threads and no locked memory.

### Results (December 2026, cif-core 2.2.5.0, lvrt 25.1.3f3, one NI Linux RT x64 unit)

| Test | Result |
|------|--------|
| Manual start, service restart, 3 unit restarts | One manager, one loader, one listener on 15882. No CIF application in the primary lvrt. |
| Second loader and plugin load (`LoadPlugin` with a new `loader_process`) | Loader started in the namespace of the manager. Plugin got its port. |
| Runtimes in the namespace | Same RR threads and locked memory as with the overlay method |
| Shared `lvrt.conf` | Same checksum before and after all tests. The mount was not visible outside the namespace. |
| Launch time | Manager 0.6 s to 1.3 s (overlay: 1.5 s, plus up to 5 s wait at boot). Loader 0.3 s (overlay: 0.9 s). |

### Mounts of the system (`LVRT_CIF_MOUNTS`)

A mount namespace starts as a copy of the mount table of the system. What comes after that depends on `LVRT_CIF_MOUNTS`:

| Value | A mount that is made after the manager start (USB drive, network share) | A mount from before the manager start that is unmounted in the system | Change to the system |
|-------|------|------|------|
| `private` (default) | Not visible to the CIF runtimes | Stays mounted in the CIF namespace until the manager stops. The device stays in use. | None |
| `follow` | Visible | Unmounted in the CIF namespace also | The script runs `mount --make-rshared /` before it makes the namespace. All mounts of the system stay shared until the next boot. |

With `private`, make all mounts that plugins use before the manager starts, or restart the manager after a mount.

With `follow`, the namespace is a slave of the system mounts: mount events come in, and the CIF mounts on `lvrt.conf` do not go out. The effect of shared mounts on other software of the unit (for example containers) was not examined. If `follow` is not possible on a system, the script logs a warning and uses `private`.

To set the value for the `cifmanager` service, put a line in `/etc/default/cifmanager`:

```
LVRT_CIF_MOUNTS=follow
```

Measured with `private` (December 2026): a later mount was not visible in the namespace, and an earlier mount stayed after the unmount in the system.

### When `lvrt.conf` is replaced outside the namespace

If a program outside the namespace replaces the shared `lvrt.conf` with a new file of the same name, Linux removes the mounts on it in all namespaces. LabVIEW does this when a project connects to the target and runs VIs (measured December 2026: the file had a new creation time, and the two mounts were gone from the CIF namespace).

| Item | Effect |
|------|--------|
| Runtimes that are in operation | None. They read their config at their start. |
| A later loader launch from the manager | The script finds no mount. It uses method 2 and writes a warning to the step log and to syslog (`launch_lvrt_cif: WARNING: ... has lost its mounts`). |
| The next manager start | Makes a new namespace with new mounts. Method 1 is fully active again. |

The manager launch writes the name of its namespace to `/var/run/lvrt-cif-namespace` (`LVRT_CIF_NSFILE`). A later launch uses it to tell "CIF namespace that lost its mounts" from "not a CIF namespace".

On a unit where LabVIEW connects to the target, restart the manager after the LabVIEW work if the protection of method 1 is necessary.

### Limits of method 1

- Inside a CIF namespace, only the child config can be launched. A launch with a different CIF config stops with an error after `LVRT_CIF_NS_WAIT` seconds.
- If the manager does not print its start line in `LVRT_CIF_READ_TIMEOUT` seconds, the script logs a warning and mounts the child config anyway.
- A later change of the shared `lvrt.conf` is not visible to the CIF runtimes. This was the same with the overlay method, which replaced all keys by the CIF config.
- Needs `unshare`, `mount` and `cmp` on the target (they are on NI Linux RT 2025Q3). Without `unshare`, or when the mount fails, the script uses method 2.

## Method 2: overlay (fallback)

Used when a mount namespace is not available, when a caller that is not root is not in a CIF namespace, or when `LVRT_CIF_METHOD=overlay`. The script puts the CIF settings into the shared `lvrt.conf` for the time of one lvrt start.

| Step | What the script does | Why |
|------|----------------------|-----|
| 1 | Waits until the primary lvrt is at least `LVRT_CIF_PRIMARY_MIN_AGE` seconds old (default 5). The age is counted from the start of `lvrt-wrapper`. | The primary lvrt reads `lvrt.conf` during its start (measured: the wrapper needs up to 0.5 s, then lvrt reads the file up to 0.3 s after its exec). |
| 2 | Takes a lock (`flock` on `/tmp/lvrt-cif-launch.lock`). | Only one launcher at a time changes `lvrt.conf`. |
| 3 | Builds the complete CIF config as a private copy (snapshot + CIF keys, with `nirtcfg`) and puts it in place with one rename. | No reader sees a half-changed file. |
| 4 | Starts `./lvrt` as `lvuser`. The new lvrt does not inherit the lock. | |
| 5 | Waits until the new lvrt has printed `Welcome to LabVIEW Real-Time` in its log, with a time limit (`LVRT_CIF_READ_TIMEOUT`, default 10 s). | lvrt prints this line after its last read of `lvrt.conf` (strace). The earlier fixed wait of 0.2 s was at the same moment as that read. |
| 6 | Puts the snapshot back with one rename and releases the lock. | |

Step 1 in detail: `nilvrt` creates `/var/run/lvrt_wrapper.pid` empty before the wrapper starts, and `S99cifmanager` runs at that same moment (measured at a unit start: the launch script and the wrapper started 2 ms apart). So an empty PID file, or a PID that does not run yet, means that the primary lvrt is coming, and the script waits for it. No PID file means that `nilvrt` is not started, and the script does not wait.

### Snapshot file (`/tmp/lvrt-cif-original.conf`)

The script copies the original config to this file while a launch is in progress and removes it after the restore. Callers can wait while the file exists.

If the file is present when a launcher has the lock, an earlier launcher stopped before its restore. The script then uses that file as the original (and logs a warning), so a config that was left with an overlay is repaired at the next launch.

### Limits of method 2

- The primary lvrt can also start at a later time (the NI daemon starts it again after a crash). If that start is in the same moment as a launch, the primary lvrt can still read a CIF config. The script cannot prevent this. Method 1 does not have this gap.
- The wait in step 1 delays the manager start at boot by up to 5 s.
- `flock` must be on the target (it is on NI Linux RT 2025Q3). Without it the script logs a warning and runs with no lock.

## Step log

Each step of the two methods writes a line with a time stamp to `/tmp/lvrt-cif-launch.log`. The first line of a launch names the method:

```
1797874178.155716417 Default_LabVIEW_Manager[7542] start (new namespace): cif=... pidfile=/var/run/cifmanager.pid
1797874179.780999329 Default_LabVIEW[7817] start (in CIF namespace mnt:[4026532215]): cif=... pidfile=/tmp/lvrt-cif-7817.pid
1797435071.206713000 Default_LabVIEW_Manager[4246] start (overlay, reason: no mount namespace (unshare)): cif=... pidfile=...
```

## Environment

| Variable | Default | Purpose |
|----------|---------|---------|
| `LVRT_CIF_METHOD` | `auto` | `overlay` = use method 2 |
| `LVRT_CIF_MOUNTS` | `private` | Method 1: `follow` = the namespace follows the mounts and unmounts of the system |
| `LVRT_CIF_CHILD_CONF` | `lvrt_cif_pluginloader.conf` adjacent to the CIF config | Method 1: config for the runtimes that the new runtime starts |
| `LVRT_CIF_NS_WAIT` | `15` | Method 1: seconds to wait until `lvrt.conf` is equal to the CIF config |
| `LVRT_CIF_READ_TIMEOUT` | `10` | Seconds to wait for the start line of the new lvrt |
| `LVRT_CIF_STEPLOG` | `/tmp/lvrt-cif-launch.log` | Step log |
| `LVRT_CIF_NSFILE` | `/var/run/lvrt-cif-namespace` | Method 1: file with the name of the last CIF namespace |
| `LVRT_CIF_SNAPSHOT` | `/tmp/lvrt-cif-original.conf` | Method 2: snapshot file |
| `LVRT_CIF_LOCK` | `/tmp/lvrt-cif-launch.lock` | Method 2: lock file |
| `LVRT_CIF_LOCK_TIMEOUT` | `120` | Method 2: seconds to wait for the lock |
| `LVRT_PRIMARY_PIDFILE` | `/var/run/lvrt_wrapper.pid` | Method 2: PID file of the primary lvrt |
| `LVRT_CIF_PRIMARY_MIN_AGE` | `5` | Method 2: minimum age (s) of the primary lvrt before the config is changed. `0` = no wait |
| `LVRT_CIF_PRIMARY_WAIT_MAX` | `30` | Method 2: longest wait (s) for the primary lvrt |

## LabVIEW System Exec: sequencing manager and plugin loader

With method 1 this guard is not necessary: no file changes, and the snapshot file does not exist. With method 2 the script serializes launches with a lock, so the guard is also not necessary for correctness. It still works in the two methods.

The plugin loader should not start while the manager launch still holds the shared snapshot (manager has not finished restoring). A simple guard before the plugin-loader launch:

```sh
/bin/sh -c 'while [ -f /tmp/lvrt-cif-original.conf ]; do sleep 0.1; done; exec /usr/local/cif/manager/loaders/launch_lvrt_cif.sh /usr/local/cif/manager/loaders/lvrt_cif_pluginloader.conf Default_LabVIEW'
```

While the wait loop runs, the manager launch is still in progress (overlay applied, restore not yet complete). After the manager removes `/tmp/lvrt-cif-original.conf`, the plugin loader can proceed.

**Note:** The race between two launches (the second one changes LIVE while the first one restores) is closed by the lock in the script.

## Zombie processes with "don't wait for completion"

If LabVIEW System Exec is configured with **don't wait for completion**, the VI does not call `wait()` on the shell it spawned. When that shell exits (after the wait loop and full launch complete), it becomes a **zombie** (`<defunct>`) until the parent reaps it. LabVIEW never reaps it, so the process entry persists.

This affects any long-running `sh -c '...'` command started with don't-wait — not a bug in the wait loop itself.

### Planned fix: async wrapper (not implemented)

**Status: to-do.** Do not use in production until the wrapper script is added and deployed.

The intended approach is a small wrapper that forks the real work into a new session and exits immediately. LabVIEW **waits on the wrapper** (returns in milliseconds), which reaps the wrapper and avoids zombies. The actual launch continues in the background under `init`.

Proposed wrapper (`launch_lvrt_cif_async.sh`):

```sh
#!/bin/sh
# Fast exit for LabVIEW System Exec (use WITH wait on completion).
# Worker is reparented to init; LV only waits milliseconds.

if [ "$1" = "--worker" ]; then
	shift
	while [ -f /tmp/lvrt-cif-original.conf ]; do sleep 0.1; done
	exec /usr/local/cif/manager/loaders/launch_lvrt_cif.sh "$@"
fi

setsid /bin/sh "$0" --worker "$@" </dev/null >>/tmp/lvrt-cif-async.log 2>&1 &
exit 0
```

LabVIEW System Exec command (once the wrapper exists):

```sh
/usr/local/cif/manager/loaders/launch_lvrt_cif_async.sh /usr/local/cif/manager/loaders/lvrt_cif_pluginloader.conf Default_LabVIEW
```

| LabVIEW setting | Value |
|-----------------|-------|
| Wait for completion | **Yes** — required so LV reaps the wrapper (wrapper exits almost immediately) |
| Effective behavior | Plugin loader still starts asynchronously; LV is not blocked for the full launch |

Log output from the background worker: `/tmp/lvrt-cif-async.log`.

### Alternatives if "wait" cannot be enabled

- **`systemd-run`** or **`start-stop-daemon`** (if available on the RT image) to detach the worker from LabVIEW's process tree.
- A **long-lived RT daemon** that accepts launch requests (e.g. via a request file) and manages its own child processes.

Without one of these patterns, don't-wait System Exec will leave zombie shells when they exit.

## Related files

| File | Role |
|------|------|
| `launch_lvrt_cif.sh` | Main launcher script |
| `lvrt_cif_manager.conf` | CIF config for the manager lvrt |
| `lvrt_cif_pluginloader.conf` | CIF config for the plugin-loader lvrt (child config of the manager namespace) |
| `launch_lvrt_cif_async.sh` | **Planned** — async wrapper for LabVIEW (not yet implemented) |

Deployed copies on RT typically live under `/usr/local/cif/manager/loaders/`.
