#!/bin/sh
# launch_lvrt_cif.sh — Start a second ./lvrt as lvuser with a CIF-style INI as its
# configuration. Prints the new lvrt PID on stdout.
#
# All lvrt processes read the same file (/etc/natinst/share/lvrt.conf). There is no
# per-process config: a local lvrt.conf by working directory, program link or hard
# link, the -pref option and LVRT_PATH were tested and have no effect (lvrt 25.1.3).
#
# Method 1 (default): private mount namespace. The shared lvrt.conf is not changed.
#
#   Called by root, outside a CIF namespace (the cifmanager service starts the manager):
#     1. Make a new mount namespace (unshare -m). By default its mounts are private:
#        a mount that is made later outside the namespace is not visible in it, and a
#        mount from before stays in it. With LVRT_CIF_MOUNTS=follow the namespace
#        follows the mounts and unmounts of the system (see the README).
#     2. In it, bind-mount the CIF config file on top of lvrt.conf.
#     3. Start ./lvrt as lvuser. The new lvrt and all its children are in the namespace.
#     4. Wait until the new lvrt has printed its start line ("Welcome to LabVIEW
#        Real-Time"). lvrt prints it after its last read of lvrt.conf (strace, 25.1.3).
#     5. Bind-mount the child config file (plugin loader) on top of lvrt.conf. From then
#        on, lvrt.conf in this namespace is the loader config.
#
#   Called inside a CIF namespace (the manager starts a plugin loader as lvuser):
#     1. Wait until lvrt.conf is equal to the requested CIF config file.
#     2. Start ./lvrt. No file is changed. No lock, no restore.
#
#   The primary lvrt (started by nilvrt) is outside the namespace and never sees CIF
#   settings. It cannot start a CIF application, at boot or after a restart.
#
#   If a program outside the namespace replaces lvrt.conf (a new file with the same
#   name; LabVIEW does this when a project connects to the target), Linux removes the
#   mounts on it in all namespaces. The runtimes that are in operation are not
#   affected. A later launch inside that namespace then uses method 2 and writes a
#   warning to the step log and to syslog. The next manager start makes a new namespace.
#
#   A user namespace (unshare -r) is not used: lvrt gets its real-time rights from file
#   capabilities, and they do not apply there (measured: no RR threads, no locked memory).
#
# Method 2 (fallback): overlay. Used when a mount namespace is not available (no
# unshare, or the mount fails), when a caller that is not root is not in a CIF
# namespace, or when LVRT_CIF_METHOD=overlay. The script puts the CIF settings into the
# shared lvrt.conf for the time of one lvrt start:
#     1. Wait until the primary lvrt is older than a minimum age. If the primary lvrt
#        reads lvrt.conf while the CIF settings are in it, it starts the CIF application
#        too (two managers after a boot).
#     2. Take a lock. Only one launcher at a time changes lvrt.conf.
#     3. Build the complete CIF config as a private copy (snapshot + CIF keys, nirtcfg)
#        and put it in place with one rename.
#     4. Start ./lvrt as lvuser.
#     5. Wait for the start line of the new lvrt. A time limit is the fallback.
#     6. Put the snapshot back with one rename. Release the lock.
#
# Each step writes a line with a time stamp to the step log. The first line of a launch
# names the method.
#
# Usage:
#   ./launch_lvrt_cif.sh <path-to-lvrt_cif.conf> <lvrt_argv_marker> [pidfile]
#
#   lvrt_argv_marker  Extra argv for ./lvrt (shown in ps). Avoid quotes/shell metacharacters.
#
# Environment (optional):
#   LVRT_CONF                 lvrt.conf path (default: /etc/natinst/share/lvrt.conf)
#   LVRT_DIR                  LabVIEW install dir (default: /usr/local/natinst/labview)
#   LVRT_CIF_METHOD           auto (default) or overlay (use method 2)
#   LVRT_CIF_MOUNTS           private (default) or follow. follow: the script makes the
#                             mounts of the system shared (mount --make-rshared /, a
#                             system-wide change until the next boot) and the new
#                             namespace a slave of them, so later mounts and unmounts
#                             of the system are visible to the CIF runtimes.
#   LVRT_CIF_CHILD_CONF       Config for the runtimes that the new runtime starts
#                             (default: lvrt_cif_pluginloader.conf adjacent to the CIF file)
#   LVRT_CIF_NS_WAIT          Inside a CIF namespace: seconds to wait until lvrt.conf is
#                             equal to the CIF file (default: 15)
#   LVRT_CIF_READ_TIMEOUT     Seconds to wait for the start line of the new lvrt
#                             (default: 10)
#   LVRT_CIF_STEPLOG          Step log (default: /tmp/lvrt-cif-launch.log)
#   LVRT_CIF_NSFILE           File with the name of the last CIF namespace
#                             (default: /var/run/lvrt-cif-namespace)
#   Method 2 only:
#   NIRTCFG                   default: /usr/local/natinst/bin/nirtcfg
#   LVRT_CIF_SNAPSHOT         Copy of the pre-overlay config while a launch is in progress
#                             (default: /tmp/lvrt-cif-original.conf). Callers can wait
#                             while this file exists.
#   LVRT_CIF_LOCK             Lock file (default: /tmp/lvrt-cif-launch.lock)
#   LVRT_CIF_LOCK_TIMEOUT     Seconds to wait for the lock (default: 120)
#   LVRT_PRIMARY_PIDFILE      PID file of the primary lvrt (default: /var/run/lvrt_wrapper.pid)
#   LVRT_CIF_PRIMARY_MIN_AGE  Minimum age in seconds of the primary lvrt before the
#                             config is changed (default: 5; 0 = no wait)
#   LVRT_CIF_PRIMARY_WAIT_MAX Longest wait in seconds for the primary lvrt (default: 30)
#
# Caller must be root or lvuser. The second runtime always runs as lvuser: root uses
# runuser(1) (also checks /sbin and /usr/sbin when PATH is minimal) or, if missing,
# script(1)+su(1) so su has a pseudo-TTY. lvuser invokes /bin/sh -l on a generated
# runner (no su; works from LabVIEW RT System Exec without a terminal).
#
# Temp dir: root-owned mktemp dirs are 0700; chmod 701 on $WORKDIR so lvuser can
# traverse and execute the runner when using runuser.
#
# Requires: setsid, nohup; lvrt binary; a sleep that accepts decimals.
# Method 1: unshare, mount, cmp. Method 2: nirtcfg; flock is used when present
# (without it the script runs with no lock and logs a warning).

set -e

# --- Paths and arguments ---
NIRTCFG="${NIRTCFG:-/usr/local/natinst/bin/nirtcfg}"   # NI tool to read/write INI keys
LIVE="${LVRT_CONF:-/etc/natinst/share/lvrt.conf}"       # Live LabVIEW RT config on disk
LVRT_DIR="${LVRT_DIR:-/usr/local/natinst/labview}"     # Directory containing ./lvrt binary
CIF="$1"                                                # Path to CIF override INI
LVRT_EXTRA="$2"                                         # Extra argv for ./lvrt (visible in ps)
PIDFILE="${3:-/tmp/lvrt-cif-$$.pid}"                    # Runner writes new lvrt PID here
LOG="/tmp/lvrt-cif-$(basename "$PIDFILE" .pid).log"     # lvrt stdout/stderr from runner
# Copy of lvrt.conf before the overlay. Present only while a launch is in progress.
STANDARD_SNAPSHOT="${LVRT_CIF_SNAPSHOT:-/tmp/lvrt-cif-original.conf}"
LOCKFILE="${LVRT_CIF_LOCK:-/tmp/lvrt-cif-launch.lock}"
LOCK_TIMEOUT="${LVRT_CIF_LOCK_TIMEOUT:-120}"
STEPLOG="${LVRT_CIF_STEPLOG:-/tmp/lvrt-cif-launch.log}"
PRIMARY_PIDFILE="${LVRT_PRIMARY_PIDFILE:-/var/run/lvrt_wrapper.pid}"
PRIMARY_MIN_AGE="${LVRT_CIF_PRIMARY_MIN_AGE:-5}"
PRIMARY_WAIT_MAX="${LVRT_CIF_PRIMARY_WAIT_MAX:-30}"
READ_TIMEOUT="${LVRT_CIF_READ_TIMEOUT:-10}"
NS_WAIT="${LVRT_CIF_NS_WAIT:-15}"                       # In a CIF namespace: wait for lvrt.conf
METHOD="${LVRT_CIF_METHOD:-auto}"                       # auto | overlay
MOUNTS="${LVRT_CIF_MOUNTS:-private}"                    # private | follow
NSFILE="${LVRT_CIF_NSFILE:-/var/run/lvrt-cif-namespace}" # Name of the last CIF namespace
BANNER="Welcome to LabVIEW Real-Time"                   # Start line that lvrt prints

TAB=$(printf '\t')                                      # Field sep: section<TAB>token<TAB>value
WORKDIR=""                                              # Temp dir for snapshot, CIF, runner
RESTORE_DONE=0                                          # 1 after happy-path restore (skip in on_exit)
MUTATED=0                                               # 1 after LIVE modified (on_exit must restore)
LOCKED=0                                                # 1 while this process holds the lock
PID=""                                                  # PID of the new lvrt
READ_RESULT=""                                          # banner | exited | timeout

# Absolute path of this script (the namespace method runs it again inside unshare).
case "$0" in
/*) SELF="$0" ;;
*) SELF="$(pwd)/$0" ;;
esac

usage() {
	echo "Usage: $0 <path-to-lvrt_cif.conf> <lvrt_argv_marker> [pidfile]" >&2
	exit 1
}

# Append one line to the step log: <epoch seconds.ns> <marker>[<pid>] <text>
# Must never stop the launch.
log_step() {
	if [ ! -e "$STEPLOG" ]; then
		(umask 000 && : >>"$STEPLOG") 2>/dev/null || true
	fi
	printf '%s %s[%s] %s\n' "$(date +%s.%N 2>/dev/null)" "${LVRT_EXTRA:-?}" "$$" "$*" >>"$STEPLOG" 2>/dev/null || true
}

# Find the first usable command from a list of names/paths.
# LabVIEW RT often runs with a minimal PATH, so we also try absolute paths like /sbin/runuser.
find_first_cmd() {
	for _p in "$@"; do
		if command -v "$_p" >/dev/null 2>&1; then
			command -v "$_p"
			return 0
		fi
		if [ -x "$_p" ]; then
			printf '%s\n' "$_p"
			return 0
		fi
	done
	return 1
}

# Parse an INI file into normalized lines: section<TAB>token<TAB>value
parse_ini_assignments() {
	_file=$1
	section=""
	while IFS= read -r raw || [ -n "$raw" ]; do
		line=$(printf '%s' "$raw" | tr -d '\r')
		line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
		case "$line" in
		'' | \#* | \;*) continue ;;
		'['*']'*)
			section=$(printf '%s' "$line" | sed 's/^\[\([^]]*\)\].*/\1/' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
			continue
			;;
		esac
		case "$line" in
		*=*)
			[ -n "$section" ] || continue
			token=${line%%=*}
			value=${line#*=}
			token=$(printf '%s' "$token" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
			value=$(printf '%s' "$value" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
			value=$(printf '%s' "$value" | sed 's/^"\(.*\)"$/\1/')
			printf '%s\t%s\t%s\n' "$section" "$token" "$value"
			;;
		esac
	done <"$_file"
}

# Unique sorted list of section<TAB>token keys (no values); used for set-difference via comm.
keys_only_sorted() {
	parse_ini_assignments "$1" | cut -f1,2 | LC_ALL=C sort -u
}

# Wait until the primary lvrt is at least PRIMARY_MIN_AGE seconds old.
# The age is counted from the start of its wrapper (lvrt-wrapper keeps its PID when it
# execs ./lvrt). Measured: the wrapper needs up to 0.5 s before the exec, and lvrt
# reads lvrt.conf for the last time 0.03 s (NUC) to 0.3 s (PXIe) after the exec.
#
# nilvrt creates the PID file empty ("touch") before the wrapper starts, and
# S99cifmanager runs at that same moment (measured at a unit start: this script and the
# wrapper started 2 ms apart). So an empty file, or a PID that does not run yet, means
# "the primary lvrt is coming": wait for it. No PID file means nilvrt is not started:
# no wait. PRIMARY_WAIT_MAX limits the wait.
wait_for_primary() {
	case "$PRIMARY_MIN_AGE" in
	'' | 0) return 0 ;;
	esac
	if [ ! -e "$PRIMARY_PIDFILE" ]; then
		log_step "primary: no pid file $PRIMARY_PIDFILE (nilvrt not started), no wait"
		return 0
	fi
	_hz=$(getconf CLK_TCK 2>/dev/null) || _hz=""
	[ -n "$_hz" ] || _hz=100
	_min_ms=$(awk -v s="$PRIMARY_MIN_AGE" 'BEGIN { printf "%d", s * 1000 }')
	_max_tries=$(awk -v s="$PRIMARY_WAIT_MAX" 'BEGIN { printf "%d", s * 10 }')
	_i=0
	_waited=0
	_state="no pid yet"
	while :; do
		if [ ! -e "$PRIMARY_PIDFILE" ]; then
			log_step "primary: pid file removed during the wait (nilvrt stopped), continuing"
			return 0
		fi
		_ppid=$(tr -d ' \r\n' <"$PRIMARY_PIDFILE" 2>/dev/null) || _ppid=""
		case "$_ppid" in
		'' | *[!0-9]*)
			_state="no pid yet"
			;;
		*)
			_stat=$(cat "/proc/$_ppid/stat" 2>/dev/null) || _stat=""
			if [ -z "$_stat" ]; then
				_state="pid $_ppid not running"
			else
				# Fields after "pid (comm) ": state is field 1, starttime is field 20.
				_rest=${_stat##*) }
				# shellcheck disable=SC2086
				set -- $_rest
				_start=${20}
				_age_ms=$(awk -v s="$_start" -v hz="$_hz" '{ printf "%d", $1 * 1000 - s * 1000 / hz }' /proc/uptime)
				if [ "$_age_ms" -ge "$_min_ms" ]; then
					log_step "primary: pid $_ppid age_ms=$_age_ms waited=$_waited"
					return 0
				fi
				_state="pid $_ppid age_ms=$_age_ms"
			fi
			;;
		esac
		if [ "$_i" -ge "$_max_tries" ]; then
			log_step "WARNING: primary lvrt not ready after ${PRIMARY_WAIT_MAX}s ($_state), continuing"
			return 0
		fi
		_waited=1
		sleep 0.1
		_i=$((_i + 1))
	done
}

# Take the launch lock on fd 9. Children that stay alive must not keep fd 9 open
# (see the runner calls: 9<&-), or the lock would stay with the new lvrt.
acquire_lock() {
	if ! command -v flock >/dev/null 2>&1; then
		log_step "WARNING: flock not found, launch runs with no lock"
		return 0
	fi
	if [ ! -e "$LOCKFILE" ]; then
		(umask 000 && : >>"$LOCKFILE") 2>/dev/null || true
	fi
	if [ ! -r "$LOCKFILE" ]; then
		log_step "WARNING: cannot read lock file $LOCKFILE, launch runs with no lock"
		return 0
	fi
	exec 9<"$LOCKFILE"
	if ! flock -w "$LOCK_TIMEOUT" 9; then
		log_step "ERROR: no lock after ${LOCK_TIMEOUT}s"
		echo "$0: could not get lock $LOCKFILE in ${LOCK_TIMEOUT}s" >&2
		exec 9<&-
		exit 1
	fi
	LOCKED=1
	log_step "lock acquired"
}

release_lock() {
	if [ "$LOCKED" -eq 1 ]; then
		flock -u 9 2>/dev/null || true
		exec 9<&-
		LOCKED=0
		log_step "lock released"
	fi
}

# Put a complete config file in place of LIVE with one rename (same directory, so the
# rename is atomic). Owner and mode come from the current LIVE. If the directory does
# not permit a rename, write the file in place.
install_live() {
	_src=$1
	_tmp="$LIVE.cif-tmp.$$"
	if cp -p "$LIVE" "$_tmp" 2>/dev/null && cat "$_src" >"$_tmp" && mv -f "$_tmp" "$LIVE"; then
		return 0
	fi
	rm -f "$_tmp" 2>/dev/null || true
	log_step "WARNING: rename into $LIVE not possible, writing in place"
	cat "$_src" >"$LIVE"
}

# Build $WORKDIR/overlay.ini = snapshot with the CIF file applied. All nirtcfg calls
# work on this private copy, not on LIVE.
build_overlay() {
	cp "$WORKDIR/snapshot.ini" "$WORKDIR/overlay.ini"

	# Remove keys present in snapshot but omitted from CIF (intentional clears in overlay).
	LC_ALL=C comm -23 "$WORKDIR/keys.snap" "$WORKDIR/keys.cif" >"$WORKDIR/to_clear_apply"
	while IFS="$TAB" read -r sec tok || [ -n "$sec" ]; do
		[ -z "$sec" ] && continue
		"$NIRTCFG" --file "$WORKDIR/overlay.ini" --clear section="$sec",token="$tok" --rm-if-empty
	done <"$WORKDIR/to_clear_apply"

	# Set every key/value from the CIF file.
	parse_ini_assignments "$WORKDIR/cif.ini" >"$WORKDIR/cif.rows"
	while IFS="$TAB" read -r sec tok val || [ -n "$sec" ]; do
		[ -z "$sec" ] && continue
		"$NIRTCFG" --file "$WORKDIR/overlay.ini" --set section="$sec",token="$tok",value="$val"
	done <"$WORKDIR/cif.rows"
}

# Number of start lines in the lvrt log of this launch (the log is appended to).
banner_count() {
	_n=$(grep -c "$BANNER" "$LOG" 2>/dev/null || true)
	[ -n "$_n" ] || _n=0
	printf '%s\n' "$_n"
}

# Wait until the new lvrt has printed its start line (it has then read lvrt.conf),
# or it has exited, or READ_TIMEOUT is over. Sets READ_RESULT.
wait_for_lvrt_read() {
	_pid=$1
	_before=$2
	_tries=$(awk -v s="$READ_TIMEOUT" 'BEGIN { printf "%d", s * 20 }')
	_i=0
	READ_RESULT=timeout
	while [ "$_i" -lt "$_tries" ]; do
		if [ "$(banner_count)" -gt "$_before" ]; then
			READ_RESULT=banner
			break
		fi
		if [ -n "$_pid" ] && ! kill -0 "$_pid" 2>/dev/null; then
			READ_RESULT=exited
			break
		fi
		sleep 0.05
		_i=$((_i + 1))
	done
	return 0
}

# True when something is mounted on LIVE in the mount namespace of this process.
# That is the mark of a CIF namespace (see launch_in_new_namespace).
live_is_mounted() {
	awk -v p="$LIVE" '$5 == p { found = 1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null
}

# True when this process is in the namespace that the last manager launch made
# (launch_in_new_namespace writes its name to NSFILE).
in_recorded_namespace() {
	[ -r "$NSFILE" ] || return 1
	_ns=$(readlink /proc/self/ns/mnt 2>/dev/null) || return 1
	[ -n "$_ns" ] && [ "$(cat "$NSFILE" 2>/dev/null)" = "$_ns" ]
}

# Generate lvrt-run.sh for lvuser: sets the LabVIEW RT environment, starts lvrt in the
# background and writes its PID.
write_runner() {
	[ -n "$WORKDIR" ] || WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/lvrt-cif-launch.XXXXXX")
	LVRT_EXTRA_SQ=$(printf '%s' "$LVRT_EXTRA" | sed "s/'/'\\\\''/g")
	RUNNER_SH="$WORKDIR/lvrt-run.sh"
	{
		printf '%s\n' '#!/bin/sh'
		printf "export LVRT_EXTRA='%s'\n" "$LVRT_EXTRA_SQ"
		printf '%s\n' \
			"trap '' HUP" \
			"cd '${LVRT_DIR}' || exit 1" \
			"ulimit -s 256" \
			'export LVRT_STATUS=${LVRT_STATUS:-NORMAL_START}'
		printf '%s\n' "export LD_LIBRARY_PATH='${LVRT_DIR}':/usr/local/natinst/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
		printf '%s\n' 'nohup setsid ./lvrt "$LVRT_EXTRA" </dev/null >>'"${LOG}"' 2>&1 &'
		printf '%s\n' "echo \$! >'${PIDFILE}'"
	} >"$RUNNER_SH"
	# lvuser must traverse WORKDIR (x) and execute the runner when launched via runuser.
	chmod 701 "$WORKDIR"
	chmod 755 "$RUNNER_SH"
}

# Start the runner as lvuser. Sets PID.
# 9<&- : the new lvrt must not inherit the lock of the overlay method.
run_runner() {
	LVUSER_UID=$(id -u lvuser 2>/dev/null) || LVUSER_UID=
	if [ "$(id -u)" -eq 0 ]; then
		RUNUSER_BIN=$(find_first_cmd runuser /sbin/runuser /usr/sbin/runuser) || RUNUSER_BIN=
		SCRIPT_BIN=$(find_first_cmd script /usr/bin/script) || SCRIPT_BIN=
		SU_BIN=$(find_first_cmd su /bin/su) || SU_BIN=
		: >"$PIDFILE"
		chown lvuser:ni "$PIDFILE" 2>/dev/null || chown lvuser "$PIDFILE"
		chmod 644 "$PIDFILE"
		chown lvuser:ni "$RUNNER_SH" 2>/dev/null || chown lvuser "$RUNNER_SH"
		if [ -n "$RUNUSER_BIN" ]; then
			"$RUNUSER_BIN" -u lvuser -- /bin/sh -l "$RUNNER_SH" 9<&-
		elif [ -n "$SCRIPT_BIN" ] && [ -n "$SU_BIN" ]; then
			"$SCRIPT_BIN" -qec "$SU_BIN -- lvuser -l -c \"/bin/sh -l '$RUNNER_SH'\"" /dev/null 9<&-
		else
			echo "$0: as root need runuser (util-linux), or script+su; or run this script as lvuser" >&2
			exit 1
		fi
	elif [ -n "$LVUSER_UID" ] && [ "$(id -u)" -eq "$LVUSER_UID" ] || [ "$(id -un)" = lvuser ]; then
		rm -f "$PIDFILE"
		/bin/sh -l "$RUNNER_SH" 9<&-
	else
		echo "$0: run as root or lvuser (other users cannot launch lvrt here)" >&2
		exit 1
	fi
	PID=$(tr -d ' \r\n' <"$PIDFILE" 2>/dev/null) || PID=""
	log_step "lvrt started: pid=${PID:-unknown}"
}

# Log the result of wait_for_lvrt_read. $1 = text to add to the time-limit warning.
report_read_result() {
	case "$READ_RESULT" in
	banner)
		log_step "lvrt start line seen"
		if ! tail -n 8 "$LOG" 2>/dev/null | grep -q "Startup Application:"; then
			log_step "WARNING: lvrt reported no startup application (see $LOG)"
		fi
		;;
	exited) log_step "WARNING: lvrt exited before its start line (see $LOG)" ;;
	*) log_step "WARNING: no lvrt start line after ${READ_TIMEOUT}s${1:+, $1}" ;;
	esac
}

# Last step of each method: verify that the new lvrt runs, print its PID.
verify_and_print_pid() {
	[ -n "$PID" ] || {
		echo "$0: empty pid in $PIDFILE" >&2
		exit 1
	}
	if ! kill -0 "$PID" 2>/dev/null; then
		log_step "ERROR: lvrt pid $PID not running"
		echo "$0: lvrt pid $PID not running; see $LOG" >&2
		exit 1
	fi
	log_step "done: pid=$PID"
	echo "$PID"
}

# Method 1, root, inside the new mount namespace (this script was started again by
# unshare -m): put the CIF config on top of lvrt.conf. Returns 1 with no mount in place
# when that is not possible; the caller then uses the overlay method.
mount_cif_config() {
	# Keep the mount changes of this namespace inside it. Without this, the bind mount
	# could be visible to the primary lvrt.
	#   private: no mount event goes in or out.
	#   slave:   mount events of the system come in, no mount event goes out.
	if [ "${LVRT_CIF_INNER_MOUNTS:-private}" = follow ]; then
		_prop=rslave
	else
		_prop=rprivate
	fi
	if ! mount "--make-$_prop" / 2>/dev/null; then
		log_step "WARNING: mount --make-$_prop failed"
		return 1
	fi
	log_step "namespace mounts: $_prop"
	if ! mount --bind "$CIF" "$LIVE" 2>/dev/null; then
		log_step "WARNING: bind mount of $CIF on $LIVE failed"
		return 1
	fi
	log_step "namespace $(readlink /proc/self/ns/mnt 2>/dev/null): $CIF mounted on $LIVE"
	# Record the namespace, so that a later launch can tell "CIF namespace that lost
	# its mounts" from "not a CIF namespace".
	(readlink /proc/self/ns/mnt >"$NSFILE" && chmod 644 "$NSFILE") 2>/dev/null || true
}

# Method 1, root, inside the new mount namespace, after mount_cif_config. Exits when
# the launch is done.
launch_in_new_namespace() {
	write_runner
	BANNERS_BEFORE=$(banner_count)
	run_runner
	wait_for_lvrt_read "$PID" "$BANNERS_BEFORE"
	report_read_result "mounting the child config"

	# Config for the runtimes that the new runtime starts (plugin loaders). The new
	# lvrt has read its own config, so the path can now show the child config.
	if [ -f "$CHILD_CONF" ] && ! cmp -s "$CHILD_CONF" "$CIF"; then
		if mount --bind "$CHILD_CONF" "$LIVE" 2>/dev/null; then
			log_step "child config $CHILD_CONF mounted on $LIVE"
		else
			log_step "ERROR: bind mount of the child config failed; launches from this runtime will not start"
		fi
	fi

	verify_and_print_pid
	exit 0
}

# Method 1, inside a CIF namespace (the caller is a child of a CIF runtime). No file is
# changed. Exits when the launch is done.
launch_in_existing_namespace() {
	_tries=$(awk -v s="$NS_WAIT" 'BEGIN { printf "%d", s * 20 }')
	_i=0
	while ! cmp -s "$CIF" "$LIVE"; do
		if [ "$_i" -ge "$_tries" ]; then
			log_step "ERROR: $LIVE is not equal to $CIF after ${NS_WAIT}s, no launch"
			echo "$0: in this CIF namespace, $LIVE is not equal to $CIF; only the child config of the namespace can be launched here" >&2
			exit 1
		fi
		sleep 0.05
		_i=$((_i + 1))
	done
	log_step "config equal after $_i polls"

	write_runner
	BANNERS_BEFORE=$(banner_count)
	run_runner
	wait_for_lvrt_read "$PID" "$BANNERS_BEFORE"
	report_read_result ""

	verify_and_print_pid
	exit 0
}

# If we modified LIVE but exit early, put the snapshot back so lvrt.conf is not left overlayed.
on_exit() {
	_ex=$?
	if [ "$RESTORE_DONE" -ne 1 ] && [ "$MUTATED" -eq 1 ] && [ -n "$WORKDIR" ] && [ -f "$WORKDIR/snapshot.ini" ]; then
		if install_live "$WORKDIR/snapshot.ini"; then
			rm -f "$STANDARD_SNAPSHOT" 2>/dev/null || true
			log_step "exit $_ex: config restored in exit handler"
		else
			log_step "ERROR: exit $_ex: restore failed, original is in $STANDARD_SNAPSHOT"
		fi
	fi
	release_lock
	[ -n "$WORKDIR" ] && rm -rf "$WORKDIR" 2>/dev/null || true
	exit "$_ex"
}

trap 'on_exit' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Validate arguments and required tools ---
[ -n "$CIF" ] && [ -f "$CIF" ] || usage
[ -n "$LVRT_EXTRA" ] || {
	echo "$0: lvrt_argv_marker (2nd argument) is required" >&2
	usage
}
[ -r "$LIVE" ] || {
	echo "$0: cannot read live config: $LIVE" >&2
	exit 1
}
[ -x "$LVRT_DIR/lvrt" ] || {
	echo "$0: lvrt not found: $LVRT_DIR/lvrt" >&2
	exit 1
}
command -v setsid >/dev/null 2>&1 || {
	echo "$0: setsid not found" >&2
	exit 1
}
command -v nohup >/dev/null 2>&1 || {
	echo "$0: nohup not found" >&2
	exit 1
}

CHILD_CONF="${LVRT_CIF_CHILD_CONF:-$(dirname "$CIF")/lvrt_cif_pluginloader.conf}"

# --- Select the method ---
FALLBACK=""
if [ "${LVRT_CIF_INNER:-}" = 1 ]; then
	# Root, started again by unshare -m (see below). The new lvrt must not get this mark.
	unset LVRT_CIF_INNER
	if mount_cif_config; then
		unset LVRT_CIF_INNER_MOUNTS
		launch_in_new_namespace
	fi
	FALLBACK="mount in the new namespace not possible"
elif [ "$METHOD" = overlay ]; then
	FALLBACK="LVRT_CIF_METHOD=overlay"
elif ! command -v cmp >/dev/null 2>&1; then
	FALLBACK="cmp not found"
elif live_is_mounted; then
	log_step "start (in CIF namespace $(readlink /proc/self/ns/mnt 2>/dev/null)): cif=$CIF pidfile=$PIDFILE"
	launch_in_existing_namespace
elif [ "$(id -u)" -eq 0 ]; then
	if command -v unshare >/dev/null 2>&1 && unshare -m true 2>/dev/null; then
		log_step "start (new namespace): cif=$CIF pidfile=$PIDFILE"
		if [ "$MOUNTS" = follow ]; then
			# The new namespace must start as a peer of the system mounts, then it is
			# made a slave (mount_cif_config). That needs shared mounts in the system
			# and an unshare that does not make the copy private.
			if unshare -m --propagation unchanged true 2>/dev/null && mount --make-rshared / 2>/dev/null; then
				log_step "LVRT_CIF_MOUNTS=follow: system mounts made shared"
				trap - EXIT INT TERM
				LVRT_CIF_INNER=1 LVRT_CIF_INNER_MOUNTS=follow exec unshare -m --propagation unchanged /bin/sh "$SELF" "$CIF" "$LVRT_EXTRA" "$PIDFILE"
			fi
			log_step "WARNING: LVRT_CIF_MOUNTS=follow not possible on this system, using private mounts"
		fi
		trap - EXIT INT TERM
		LVRT_CIF_INNER=1 LVRT_CIF_INNER_MOUNTS=private exec unshare -m /bin/sh "$SELF" "$CIF" "$LVRT_EXTRA" "$PIDFILE"
	fi
	FALLBACK="no mount namespace (unshare)"
elif in_recorded_namespace; then
	FALLBACK="this CIF namespace has lost its mounts on lvrt.conf (the file was replaced outside the namespace)"
	log_step "WARNING: $FALLBACK"
	logger -t launch_lvrt_cif "WARNING: $LVRT_EXTRA: $FALLBACK; using the overlay method until the next manager start" 2>/dev/null || true
else
	FALLBACK="caller is not root and not in a CIF namespace"
fi

# =====================================================================================
# Method 2: overlay (fallback)
# =====================================================================================
[ -x "$NIRTCFG" ] || {
	echo "$0: nirtcfg not executable: $NIRTCFG" >&2
	exit 1
}

log_step "start (overlay, reason: $FALLBACK): cif=$CIF pidfile=$PIDFILE"

# --- Step 1: Do not change the config while the primary lvrt is in its start ---
wait_for_primary

# --- Step 2: One launcher at a time ---
acquire_lock

# --- Step 3: Snapshot, then build the CIF config as a private copy ---
WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/lvrt-cif-launch.XXXXXX")
if [ -f "$STANDARD_SNAPSHOT" ]; then
	# We hold the lock, so no launch is in progress. A snapshot file here means that
	# an earlier launcher stopped before its restore. LIVE can still have its overlay,
	# and this file is the true original.
	cp "$STANDARD_SNAPSHOT" "$WORKDIR/snapshot.ini"
	log_step "WARNING: found $STANDARD_SNAPSHOT from an earlier launch, using it as the original"
else
	cp "$LIVE" "$WORKDIR/snapshot.ini"
	cp "$WORKDIR/snapshot.ini" "$STANDARD_SNAPSHOT" 2>/dev/null || true
	chmod 644 "$STANDARD_SNAPSHOT" 2>/dev/null || true
fi
cp "$CIF" "$WORKDIR/cif.ini"

keys_only_sorted "$WORKDIR/snapshot.ini" >"$WORKDIR/keys.snap"
keys_only_sorted "$WORKDIR/cif.ini" >"$WORKDIR/keys.cif"
build_overlay

# --- Step 4: Generate lvrt-run.sh for lvuser to start ./lvrt in the background ---
write_runner
BANNERS_BEFORE=$(banner_count)

# --- Step 5: Put the CIF config in place (one rename), then start lvrt as lvuser ---
MUTATED=1
install_live "$WORKDIR/overlay.ini"
log_step "overlay in place"
run_runner

# --- Step 6: Wait until the new lvrt has read the config ---
wait_for_lvrt_read "$PID" "$BANNERS_BEFORE"
report_read_result "restoring config"

# --- Step 7: Put the original config back (one rename) ---
install_live "$WORKDIR/snapshot.ini"
RESTORE_DONE=1
rm -f "$STANDARD_SNAPSHOT" 2>/dev/null || true
log_step "config restored"
release_lock

# --- Step 8: Verify that lvrt is still running, print its PID ---
verify_and_print_pid
