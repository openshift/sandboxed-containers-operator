#!/bin/bash

# TODO: Use Envars for path and code dependant variables in the script

# include common functions from lib.sh
# shellcheck source=/dev/null
source "$(dirname "$0")"/lib.sh

set -euo pipefail

# get_extension_rpms
# Derives the RPM set to install from the extension image itself, instead
# of a hardcoded package list: extensions.json in the image names the
# packages of the "sandboxed-containers" component, and dnf resolves their
# full closure against the extension repo (the image carries every
# dependency a RHEL CoreOS base may not provide, which is what makes this
# work across el9/el10 bases and architectures).
# Kernel packages are excluded: repoquery cannot see the booted OS, so the
# closure pulls kernels in even though the base image already provides
# them; layering kernels from the extensions repo would pin them outside
# the OS update flow.
get_extension_rpms() {
	local ext=/usr/share/rpm-ostree/extensions
	local pkgs metadata=""

	# Two layouts exist: el9 keeps extensions.json inside the RPM
	# directory; OCP 5 (RHCOS 10) keeps it next to it, and its schema
	# is a flat {<package>: <evr.arch>} manifest with no per-component
	# grouping.
	local candidate
	for candidate in "${ext}/extensions.json" "${ext%/*}/extensions.json"; do
		if [[ -f "${candidate}" ]]; then
			metadata="${candidate}"
			break
		fi
	done
	[[ -n "${metadata}" ]] || {
		echo "get_extension_rpms: extensions.json not found in or next to ${ext} (unexpected extension image)" >&2
		return 1
	}

	# jq only exits non-zero on malformed input; an absent key and the
	# flat OCP 5 schema both yield an empty result instead
	if ! pkgs="$(chroot /host jq -r '.extensions["sandboxed-containers"].packages[]?' < "${metadata}" 2>/dev/null)"; then
		echo "get_extension_rpms: cannot parse ${metadata}" >&2
		return 1
	fi
	if [[ -z "${pkgs//[[:space:]]/}" ]]; then
		# No component metadata (the flat OCP 5 schema): the seed is
		# kata-containers itself, exactly what the el9 schema lists for
		# the sandboxed-containers component.
		if chroot /host jq -e '."kata-containers"' < "${metadata}" >/dev/null 2>&1; then
			echo "get_extension_rpms: no component metadata in ${metadata}; seeding from kata-containers" >&2
			pkgs="kata-containers"
		else
			echo "get_extension_rpms: no sandboxed-containers packages in ${metadata}" >&2
			return 1
		fi
	fi

	local component_rpms dependency_rpms
	if ! component_rpms="$(dnf repoquery --disablerepo='*' --repofrompath=ext,"${ext}" --enablerepo=ext \
		--qf '%{name}-%{version}-%{release}.%{arch}.rpm' ${pkgs} 2>/dev/null)"; then
		echo "get_extension_rpms: dnf repoquery failed for the component packages" >&2
		return 1
	fi
	if ! dependency_rpms="$(dnf repoquery --disablerepo='*' --repofrompath=ext,"${ext}" --enablerepo=ext \
		--requires --resolve --recursive ${pkgs} \
		--qf '%{name}-%{version}-%{release}.%{arch}.rpm' 2>/dev/null)"; then
		echo "get_extension_rpms: dnf repoquery failed for the dependency closure" >&2
		return 1
	fi

	# Keep valid RPM filenames only: on unsubscribed systems dnf prints
	# subscription-manager notices ("This system is not registered...",
	# "Unable to read consumer identity") to STDOUT, not stderr, and an
	# empty first line is possible; none of those end in .rpm.
	local rpms
	rpms="$(printf '%s\n%s\n' "$component_rpms" "$dependency_rpms" | grep -E '\.rpm$' | sort -u | grep -v '^kernel' || true)"

	if [[ -z "${rpms//[[:space:]]/}" ]]; then
		echo "get_extension_rpms: dnf could not resolve the package closure" >&2
		return 1
	fi

	local rpm_count
	rpm_count=$(echo "${rpms}" | wc -l | tr -d ' ')
	echo "get_extension_rpms: resolved ${rpm_count} RPMs for the sandboxed-containers set" >&2
	echo "${rpms}" | sed "s|^|${ext}/|"
}

# label the node with the passed state
label_node() {
	local state="$1"
	kubectl label node "${NODE_NAME}" "${NODE_LABEL}=${state}" --overwrite
}

set_status_installed() {
	label_node "installed"
}

set_status_installing() {
	label_node "installing"
}

set_status_uninstalling() {
	label_node "uninstalling"
}

set_status_uninstalled() {
	label_node "uninstalled"
}

extract_scriptlet() {
    # Extract the script from the given phase in the RPM
    # RPM scriptlet $1 meanings:
    #   1 = initial installation
    #   0 = package removal (preuninstall/postuninstall)
    local phase=$1
    local rpm_path="$2"
    local arg_value=${3:-1}  # Default to 1 (install) if not specified
    rpm -qp --scripts "$rpm_path" |
        awk '/^'$phase' scriptlet \(using .*\):/{found=1;next} /^[a-z]+ (scriptlet \(using .*\):|program:)/{found=0} found { gsub("\\$1","'"$arg_value"'"); print }'
}

# get_tracked_request_set
# Prints the request set of the deployment a new transaction would modify
# (the staged deployment when one exists, else the booted one): repo
# packages as plain names, locally layered RPMs as full NEVRA strings.
# The deployment selection mirrors record_installed_rpms and
# uninstall_kata below.
get_tracked_request_set() {
	chroot /host bash -c '
		set -o pipefail
		rpm-ostree status --json | jq -r "
		  if any(.deployments[]; .staged)
		  then [.deployments[] | select(.staged)]
		  else [.deployments[] | select(.booted)] end
		  | .[0]
		  | ((.\"requested-packages\" // []) + (.\"requested-local-packages\" // []))
		  | .[]"
	'
}

# tracked_request_for NAME INSTALLED_NEVRA REQUEST_SET
# Resolves the --uninstall argument for a package rpm-ostree is tracking,
# in the exact tracked form: the plain name for repo-requested packages,
# the full NEVRA for locally-requested ones (rpm-ostree accepts the
# tracked string as-is; the local form equals the installed NEVRA, which
# disambiguates names that are prefixes of other package names, e.g.
# binutils vs binutils-gold). Prints nothing when the package is not in
# the request set - it was dependency-layered, or is live-only - because
# --uninstall for it is rejected by rpm-ostree with "not currently
# requested". Callers install over such packages instead, which upgrades
# them and promotes them to the requested-local set.
tracked_request_for() {
	local name="$1" installed_nevra="$2" request_set="$3"

	if grep -xqF "$name" <<<"$request_set"; then
		echo "$name"
		return 0
	fi

	if grep -xqF "$installed_nevra" <<<"$request_set"; then
		echo "$installed_nevra"
		return 0
	fi

	return 1
}

install_kata() {
	# Compares installed and available package versions. If any packages need
	# installing or upgrading, stages them with rpm-ostree install then applies
	# live with rpm-ostree apply-live --allow-replacement so changes take effect
	# immediately without a node reboot. rpm-ostree cannot upgrade local layered
	# packages in-place, so outdated versions that rpm-ostree is tracking are
	# uninstalled first; outdated packages outside its request set
	# (dependency-layered or live-only) are installed over, which upgrades
	# them and promotes them to the requested-local set.

	# If a prior uninstall_kata staged the removal of kata-containers, rpm -q
	# below still sees kata as installed (the booted deployment still has it)
	# and would skip reinstalling — leaving the staged removal to silently drop
	# kata at the next reboot. Detect and cancel that staged removal now.
	if chroot /host bash -c "
		s=\$(rpm-ostree status --json)
		n_staged=\$(echo \"\$s\" | jq '[.deployments[] | select(.staged)] | length')
		[[ \$n_staged -eq 0 ]] && exit 1
		n_kata_staged=\$(echo \"\$s\" | jq '[.deployments[] | select(.staged) | ((.\"requested-packages\" // []) + (.\"requested-local-packages\" // []))[] | select(startswith(\"kata-containers\"))] | length')
		n_kata_booted=\$(echo \"\$s\" | jq '[.deployments[] | select(.booted) | ((.\"requested-packages\" // []) + (.\"requested-local-packages\" // []))[] | select(startswith(\"kata-containers\"))] | length')
		[[ \$n_kata_booted -gt 0 && \$n_kata_staged -eq 0 ]]
	"; then
		echo "Staged removal of kata-containers detected; cancelling pending deployment"
		chroot /host rpm-ostree cleanup -p
	fi

	# Mirror case: a prior install_kata staged packages but the live overlay
	# was lost (e.g., pod crashed, or prior image lacked --apply-live).
	# Packages sit in the staged deployment but rpm -q (which reads the
	# booted rpmdb) reports them as "not installed", so the version-check
	# loop below would try to rpm-ostree install them again — which fails
	# with "already layered". Apply the staged deployment live instead.
	if chroot /host bash -c "
		s=\$(rpm-ostree status --json)
		n_staged=\$(echo \"\$s\" | jq '[.deployments[] | select(.staged)] | length')
		[[ \$n_staged -eq 0 ]] && exit 1
		n_kata_staged=\$(echo \"\$s\" | jq '[.deployments[] | select(.staged) | ((.\"requested-packages\" // []) + (.\"requested-local-packages\" // []))[] | select(startswith(\"kata-containers\"))] | length')
		n_kata_booted=\$(echo \"\$s\" | jq '[.deployments[] | select(.booted) | ((.\"requested-packages\" // []) + (.\"requested-local-packages\" // []))[] | select(startswith(\"kata-containers\"))] | length')
		[[ \$n_kata_staged -gt 0 ]]
	"; then
		echo "Packages staged for installation but not live; applying staged deployment"
		chroot /host rpm-ostree apply-live --allow-replacement
	fi

	local uninstall_list=()
	local install_rpms=()

	# The exact RPM set, derived from the extension image
	local rpm_files
	rpm_files="$(get_extension_rpms)"

	# The request set of the deployment the transaction below will modify,
	# used to decide which outdated packages rpm-ostree can uninstall.
	local tracked_request_set
	if ! tracked_request_set="$(get_tracked_request_set)"; then
		echo "Failed to inspect rpm-ostree deployments" >&2
		exit 1
	fi

	# Process each RPM; valid_rpms keeps the paths that passed both
	# reads so later stages (re-staging) never see a bad path
	local valid_rpms=()
	for rpm_path in $rpm_files; do
		package=$(rpm -qp --qf '%{name}' "$rpm_path" 2>/dev/null) || {
			echo "Cannot read package name from $rpm_path"
			continue
		}

		# Get available version
		available_version=$(rpm -qp "$rpm_path" 2>/dev/null) || {
			echo "Cannot read $rpm_path"
			continue
		}
		valid_rpms+=("$rpm_path")

		# Check installed version
		installed_version=$(chroot /host rpm -q "$package" 2>/dev/null || true)

		# If the package is not installed rpm -q gives back an error message instead of the package name
		if [[ "$installed_version" == "$package-"* ]]; then
			if [[ "$installed_version" != "$available_version" ]]; then
				echo "$package is outdated: $installed_version -> $available_version"
				# Only uninstall packages rpm-ostree is tracking, in the
				# exact form they are tracked as. --uninstall of anything
				# else (a dependency-layered package, installed as an
				# implicit dependency of a previously requested
				# kata-containers, or a live-only package after apply-live)
				# fails the whole transaction with "not currently
				# requested". Installing the local RPM over it instead
				# upgrades the dependency and promotes it to the
				# requested-local set in the same transaction, so future
				# upgrades can uninstall it cleanly.
				if tracked="$(tracked_request_for "$package" "$installed_version" "$tracked_request_set")"; then
					uninstall_list+=("$tracked")
				else
					echo "$package is not in the rpm-ostree request set; installing over it without uninstall"
				fi
				install_rpms+=("$rpm_path")
			else
				echo "$package is already up-to-date: $installed_version"
			fi
		else
			echo "$package is not installed"
			install_rpms+=("$rpm_path")
		fi
	done

	# If all packages are live and up-to-date, check they're also staged in
	# rpm-ostree. After an uninstall cycle without a reboot, packages remain
	# live via --apply-live but are absent from the staged deployment. Without
	# re-staging, a subsequent uninstall would fail with "not currently
	# requested". Force a re-stage if kata is not tracked in any deployment.
	if [[ ${#install_rpms[@]} -eq 0 ]]; then
		local n_kata_tracked
		n_kata_tracked=$(chroot /host bash -c '
			rpm-ostree status --json | jq "[.deployments[] |
			  ((.\"requested-packages\" // []) + (.\"requested-local-packages\" // []))[]]
			| map(select(startswith(\"kata-containers\"))) | length" 2>/dev/null || echo 0
		')
		if [[ "${n_kata_tracked:-0}" -eq 0 ]]; then
			echo "Packages live but absent from rpm-ostree deployments; re-staging all packages"
			for rpm_path in "${valid_rpms[@]}"; do
				install_rpms+=("$rpm_path")
			done
		fi
	fi

	local fresh_install=false

	if [[ ${#install_rpms[@]} -gt 0 ]]; then
		fresh_install=true
		set_status_installing

		# Prepare working directory
		mkdir -p /host/tmp/extensions/

		# Copy only needed RPMs
		for rpm_path in "${install_rpms[@]}"; do
			cp "$rpm_path" /host/tmp/extensions/
		done

		# Stage packages first, then apply live in a separate step.
		# rpm-ostree install does not accept --allow-replacement (only
		# the apply-live subcommand does).
		install_cmd="rpm-ostree install"
		for pkg in "${uninstall_list[@]}"; do
			install_cmd+=" --uninstall=$pkg"
		done
		for rpm_path in "${install_rpms[@]}"; do
			rpm_filename=$(basename "$rpm_path")
			install_cmd+=" /tmp/extensions/$rpm_filename"
		done

		# Run install inside chroot
		echo "Running in chroot: $install_cmd"
		chroot /host bash -c "$install_cmd"

		# Record what we layered, before anything else can fail
		record_installed_rpms "${install_rpms[@]}"

		chroot /host rpm-ostree apply-live --allow-replacement

		# rpm-ostree apply-live updates /usr immediately but
		# /etc changes from RPMs only land after reboot
		# (OSTree three-way merge).
		# Extract the /etc files we find in the rpms.
		# This is notably necessary for CRI-O drop-ins so that the CRI-O
		# restart below is effective
		for rpm_path in "${install_rpms[@]}"; do
			mapfile -t etc_files < <(rpm -qpl "$rpm_path" | sed -n 's|^/etc/|etc/|p')
			local real_etc_files=()
			for f in "${etc_files[@]}"; do
				[[ -f "/host/usr/$f" ]] && real_etc_files+=("$f")
			done
			if [[ ${#real_etc_files[@]} -gt 0 ]]; then
				(cd /host/usr; tar cf - "${real_etc_files[@]}") | chroot /host tar xf -
			fi
		done

		# rpm-ostree --apply-live does not run RPM scriptlets
		# Run the scriptlets manually in host context
		# Normally this includes:
		# 1. postinstall: Building host-kernel derived kata VM image
		# 2. posttrans:	  Running the SELinux steps
		for phase in postinstall posttrans; do
			for rpm_path in "${install_rpms[@]}"; do
				scriptlet="$(extract_scriptlet "$phase" "$rpm_path")"
				[[ -n "$scriptlet" ]] && chroot /host /bin/sh -c "$scriptlet"
			done
		done

		# The posttrans scriptlet installs SELinux modules (e.g. osc_monitor)
		# into the module store and compiles the policy binary on disk, but
		# --apply-live does not reload the kernel's in-memory SELinux policy.
		# Without this, new SELinux types are invisible until the next reboot.
		chroot /host /sbin/load_policy

		# Clean up temp dir
		rm -rf /host/tmp/extensions/
	fi

	# Post-install verification and repair. If a prior run completed
	# rpm-ostree install but crashed before finishing post-install steps
	# (/etc extraction, scriptlets, CRI-O restart), the packages look
	# installed but the node is half-configured. Each check is idempotent.
	local needs_crio_restart="$fresh_install"

	# Ensure /etc files from RPMs are in place (CRI-O drop-in configs).
	# On fresh install these were just extracted above; this catches the
	# case where a prior run crashed before /etc extraction completed.
	for rpm_path in $rpm_files; do
		[[ -f "$rpm_path" ]] || continue
		mapfile -t etc_files < <(rpm -qpl "$rpm_path" | sed -n 's|^/etc/|etc/|p')
		local repair_files=()
		for f in "${etc_files[@]}"; do
			[[ -f "/host/usr/$f" ]] && ! chroot /host test -e "/$f" && repair_files+=("$f")
		done
		if [[ ${#repair_files[@]} -gt 0 ]]; then
			echo "Post-install configs missing, extracting from RPM: ${repair_files[*]}"
			(cd /host/usr; tar cf - "${repair_files[@]}") | chroot /host tar xf -
			needs_crio_restart=true
		fi
	done

	# The repair above only fires when drop-in files are MISSING. A prior
	# run can also crash between extracting the drop-ins into /etc and the
	# restart below (osbuilder failure under set -euo pipefail, load_policy
	# failure, OOM kill, node drain, even the status-label kubectl call).
	# The node is then left with the drop-ins on disk while the running
	# CRI-O never loaded the kata handler, and no file-presence check can
	# see it: packages are installed, the drop-ins are present, the
	# SELinux module is loaded, so every later run reports "Installation
	# complete" without restarting CRI-O. The node stays permanently
	# broken for kata while every health signal is green -- the node label
	# already says installed (set before the restart, since the restart
	# kills this pod) and KataConfig derives COMPLETED from that label --
	# and every kata pod fails with "failed to find runtime handler kata".
	#
	# Detect the stale handler from process state instead of file state:
	# if the running CRI-O started before the newest kata drop-in landed
	# in /etc, it cannot have the handler loaded, and only a restart
	# registers it (a reload/SIGHUP re-reads the config struct but does
	# not rebuild the OCI handler map; see the restart below).
	#
	# Use the inode change time (%Z), not the modification time: the
	# drop-ins are extracted from the RPMs with tar, which preserves the
	# archive's mtimes, so a drop-in written to /etc this minute can carry
	# an mtime weeks old (the RPM build date). Comparing that against a
	# recently restarted CRI-O would miss the stale handler. ctime
	# reflects when the file actually landed in /etc and cannot be
	# restored by tar, so it always postdates the extraction. Note that
	# the boot time in /proc/stat is integer seconds, so the CRI-O start
	# time anchored to it can be up to one second early. When both
	# timestamps fall in the same second their order cannot be
	# established, and the comparison treats a tie as stale: a false
	# positive costs one extra CRI-O restart (the next run then sees
	# CRI-O clearly newer and does not restart again), while a false
	# negative is the permanent handler-not-live state this check exists
	# to repair.
	local crio_started dropin_ctime
	# Which files to check is derived from the RPM manifests rather than
	# a hardcoded 50-kata* pattern: the RPMs own the drop-in filenames
	# and could rename them without knowing about this check, which
	# would silently stop it from matching. This mirrors the /etc
	# extraction above, which already trusts rpm -qpl. When no extension
	# RPMs are available (drop-ins left by an earlier run whose RPMs are
	# gone from the image), fall back to the 50-kata* glob.
	local crio_dropins=()
	for rpm_path in $rpm_files; do
		[[ -f "$rpm_path" ]] || continue
		mapfile -t rpm_crio_files < <(rpm -qpl "$rpm_path" | grep '^/etc/crio/')
		crio_dropins+=("${rpm_crio_files[@]}")
	done
	if [[ ${#crio_dropins[@]} -eq 0 ]]; then
		# shellcheck disable=SC2016  # glob runs on the host, not in this pod
		mapfile -t crio_dropins < <(chroot /host bash -c \
			'ls /etc/crio/crio.conf.d/50-kata* 2>/dev/null')
	fi
	# shellcheck disable=SC2016  # expansions run on the host, not in this pod
	if [[ "$needs_crio_restart" != "true" ]] && [[ ${#crio_dropins[@]} -gt 0 ]] \
		&& dropin_ctime=$(chroot /host bash -c '
				for f in "$@"; do stat -c %Z "$f" 2>/dev/null; done | sort -n | tail -1
			' bash "${crio_dropins[@]}" 2>/dev/null) \
		&& [[ "$dropin_ctime" =~ ^[0-9]+$ ]]; then
		# Treat an unknown CRI-O start time as handler-not-live: a restart
		# then starts CRI-O with the drop-ins loaded. The start time is
		# unknown when CRI-O is not running, when it vanishes between
		# pgrep and reading /proc, or when a host tool is missing -- pgrep,
		# getconf, sed and awk are RHCOS base-image binaries (procps-ng,
		# glibc-common, coreutils, gawk), the same layer as the systemctl,
		# rpm and tar used elsewhere in this script; any of them absent
		# makes the inner script exit 1 and land here, so a missing binary
		# costs one extra restart rather than a missed repair. The outer
		# guard already skips the whole check when the drop-in ctime itself
		# cannot be read, so no unreadable state reaches here.
		if ! crio_started=$(chroot /host bash -c '
				p=$(pgrep -x crio | head -1)
				[ -n "$p" ] || exit 1
				# Kernel-recorded start time: field 22 of /proc/<pid>/stat
				# is the process start in clock ticks since boot. Anchor it
				# to the wall clock with the boot time rather than deriving
				# now-minus-elapsed, which drifts when the clock steps
				# (NTP) while CRI-O runs.
				btime=$(sed -n "s/^btime //p" /proc/stat)
				hz=$(getconf CLK_TCK)
				# Strip "pid (comm) " first so a comm containing spaces
				# cannot shift the field count; starttime is then field 20.
				start_ticks=$(sed "s^.*)^ ^" /proc/$p/stat | awk "{print \$20}")
				[ -n "$btime" ] && [ -n "$hz" ] && [ -n "$start_ticks" ] || exit 1
				echo $(( btime + start_ticks / hz ))
			' 2>/dev/null) \
			|| [[ ! "$crio_started" =~ ^[0-9]+$ ]]; then
			echo "CRI-O not running or start time unknown; kata handler not live"
			needs_crio_restart=true
		elif [[ "$dropin_ctime" -ge "$crio_started" ]]; then
			echo "CRI-O did not start after the kata drop-ins were written; kata handler not live"
			needs_crio_restart=true
		fi
	fi

	# Ensure scriptlets have run (SELinux modules). The posttrans
	# scriptlet installs the osc_monitor SELinux module; if it is absent,
	# re-run all scriptlets and reload the policy.
	if ! chroot /host semodule -l 2>/dev/null | grep -q osc_monitor; then
		echo "SELinux module osc_monitor missing, running scriptlets"
		for rpm_path in $rpm_files; do
			[[ -f "$rpm_path" ]] || continue
			for phase in postinstall posttrans; do
				scriptlet="$(extract_scriptlet "$phase" "$rpm_path")"
				[[ -n "$scriptlet" ]] && chroot /host /bin/sh -c "$scriptlet"
			done
		done
		chroot /host /sbin/load_policy
	fi

	# The module store (semodule -l) may list osc_monitor even though the
	# kernel's in-memory policy does not contain the type. This happens
	# when load_policy ran before a CRI-O restart that killed this pod:
	# the on-disk store survives but the kernel policy reverts. Verify the
	# type is actually usable and reload if not.
	if chroot /host semodule -l 2>/dev/null | grep -q osc_monitor &&
	   ! chroot /host runcon -t osc_monitor.process /bin/true 2>/dev/null; then
		echo "SELinux type osc_monitor.process not in kernel policy, reloading"
		chroot /host /sbin/load_policy
	fi

	# Ensure the kata VM kernel/initrd exist. The kata-osbuilder.sh script
	# builds a host-kernel-derived initrd and symlinks the kernel. When
	# packages were already present or the RPM postinstall scriptlet failed
	# silently inside the DaemonSet chroot, these files may be missing.
	#
	# Run the osbuilder with TMPDIR on an exec-permitting directory.
	# rootfs.sh assembles the guest rootfs in $(mktemp -t) — /tmp by
	# default — and verifies the freshly installed kata-agent with
	# [[ -x ]]. On hosts where /tmp is mounted noexec (IBM Cloud ROKS
	# RHCOS workers enable tmp.mount with noexec), access(X_OK) honors
	# MNT_NOEXEC, so the check fails even though the agent was just
	# installed with mode 0755, and the build aborts with "kata-agent is
	# not installed". /var/tmp lives on the root filesystem and permits
	# execution, and mktemp honors TMPDIR, so the build succeeds there.
	#
	# This replaces the CLOUD_PROVIDER=ibmcloud skip introduced in #2598,
	# which attributed the failure to strip(1) corrupting the dynamically
	# linked kata-agent PIE. That diagnosis does not hold: strip exits 0
	# and leaves a valid executable, and the [[ -x ]] failure reproduces
	# on any 0755 file placed under /tmp on these nodes, before strip
	# runs. Removing the skip also restores the local kata (QEMU) runtime
	# on IBM Cloud, which deployments use alongside kata-remote.
	#
	# TODO: pure peer-pods deployments do not need the local kata VM stack
	# at all; the controller could skip it when enablePeerPods is set and
	# no local runtime class is requested.
	if ! chroot /host test -e /var/cache/kata-containers/osbuilder-images/kata.kernel; then
		echo "kata VM kernel/initrd missing, running kata-osbuilder.sh"
		chroot /host mkdir -p /var/cache/kata-containers/osbuilder-images
		chroot /host env TMPDIR=/var/tmp /usr/libexec/kata-containers/osbuilder/kata-osbuilder.sh
	fi

	# Set label before CRI-O restart (restart kills this pod).
	set_status_installed

	if [[ "$needs_crio_restart" == "true" ]]; then
		# Restart CRI-O to pick up the new runtime configuration. A reload
		# (SIGHUP) only re-reads the config struct; it does not rebuild the
		# internal OCI handler map, so kata would not appear as a valid runtime
		# until the next full CRI-O start.
		chroot /host systemctl restart crio
	fi
}

# installed_rpms_record
# The record of what this script installed, so a later uninstall removes
# exactly that set even if the user layers their own local RPMs in
# between (requested-local-packages alone cannot distinguish them).
installed_rpms_record=/host/var/lib/openshift-sandboxed-containers/installed-rpms

# record_installed_rpms RPM-PATH...
# Persists the ownership record after a successful staging: the full
# NEVRA (the rpm-ostree tracked form, epoch included) of every RPM this
# script just staged, plus entries carried over from an existing record
# that are still tracked. Carrying over keeps the record correct across
# re-runs that stage nothing (everything up-to-date) or only part of the
# set. Local RPMs the user layered are never staged by this script and
# so never enter the record.
record_installed_rpms() {
	local tracked existing
	if ! tracked="$(chroot /host bash -c '
		set -o pipefail
		rpm-ostree status --json | jq -r "
		  if any(.deployments[]; .staged)
		  then [.deployments[] | select(.staged) |
		    (.\"requested-local-packages\" // [])[]]
		  else [.deployments[] | select(.booted) |
		    (.\"requested-local-packages\" // [])[]] end | unique | .[]"
	')"; then
		echo "record_installed_rpms: could not read rpm-ostree status; keeping any existing record" >&2
		return 0
	fi
	existing="$(read_installed_rpms 2>/dev/null || true)"

	local record="" line rpm_path nevra
	# Keep still-tracked entries from an existing record
	if [[ -n "${existing//[[:space:]]/}" ]]; then
		while read -r line; do
			[[ -n "$line" ]] || continue
			if [[ -n "$tracked" ]] && echo "$tracked" | grep -qxF "$line"; then
				record+="${line}"$'\n'
			fi
		done <<< "$existing"
	fi
	# Add the packages this run staged
	for rpm_path in "$@"; do
		[[ -n "$rpm_path" ]] || continue
		nevra=$(rpm -qp --qf '%{NAME}-%|EPOCH?{%{EPOCH}:}|%{VERSION}-%{RELEASE}.%{ARCH}' "$rpm_path" 2>/dev/null) || continue
		[[ -n "$nevra" ]] || continue
		echo "$record" | grep -qxF "$nevra" || record+="${nevra}"$'\n'
	done

	[[ -n "${record//[[:space:]]/}" ]] || return 0
	mkdir -p "$(dirname "${installed_rpms_record}")"
	printf '%s' "$record" > "${installed_rpms_record}"
}

read_installed_rpms() {
	[[ -r "${installed_rpms_record}" ]] || return 1
	cat "${installed_rpms_record}"
}

# select_uninstall_args TRACKED
# Prints the packages to uninstall from the tracked set: intersected
# with the operator's own record when present; for installs that
# predate the record, the whole tracked local set (local packages were
# installed from the extension image by convention).
select_uninstall_args() {
	local tracked="$1"
	local ours
	if ours="$(read_installed_rpms)"; then
		local pkg
		for pkg in $tracked; do
			echo "$ours" | grep -qxF "$pkg" && echo "$pkg"
		done
	else
		echo "$tracked"
	fi
}

uninstall_kata() {
	# If kata-containers is already uninstalled, mark the node and sleep to
	# prevent DaemonSet pod restarts. Otherwise, stage removal via rpm-ostree
	# uninstall (takes effect at next reboot) and immediately clean up CRI-O
	# config so kata becomes unavailable without waiting for that reboot.
	installed_version=$(chroot /host rpm -q kata-containers 2>/dev/null || true)
	if [[ "$installed_version" == "package kata-containers is not installed" ]]; then
		echo "Package already uninstalled"
		set_status_uninstalled
		sleep infinity
	fi

	# Set installation status to uninstalling
	set_status_uninstalling

	# rpm-ostree uninstall does not support --apply-live (only install does).
	# Stage the removal for the next boot; clean up CRI-O config immediately
	# so kata becomes unavailable without waiting for a reboot.
	#
	# Only uninstall packages that rpm-ostree is currently tracking. After a
	# reinstall where packages were live but not re-staged, they won't appear
	# in requested-packages and the uninstall command would fail with "not
	# currently requested". Packages absent from all deployments are already
	# absent from the staged deployment and need no further action.
	local ostree_pkg_list
	# Select the staged deployment's set when a staged deployment
	# exists, else the booted one: rollback deployments can carry older
	# NEVRAs of the same packages, which are not layered anymore, and
	# after uninstall stages the removal the staged deployment's empty
	# set is final - re-importing the booted set on a re-run would make
	# rpm-ostree uninstall fail with "not currently requested".
	if ! ostree_pkg_list=$(chroot /host bash -c '
		set -o pipefail
		rpm-ostree status --json | jq -r "
		  if any(.deployments[]; .staged)
		  then [.deployments[] | select(.staged) |
		    (.\"requested-local-packages\" // [])[]]
		  else [.deployments[] | select(.booted) |
		    (.\"requested-local-packages\" // [])[]] end | unique | .[]" 2>/dev/null
	'); then
		echo "Failed to inspect rpm-ostree deployments" >&2
		exit 1
	fi
	# Locally layered packages are ours when this script installed them;
	# the ownership record keeps user-layered local RPMs out of the
	# removal set. rpm-ostree tracks the set as full NEVRA strings
	# (e.g. "kata-containers-3.31.0-6.rhaos4.19.el9.x86_64"), which
	# rpm-ostree uninstall accepts as-is. Repo-installed packages
	# (requested-packages, plain names) may belong to the user and are
	# never considered.
	local uninstall_args=()
	while read -r pkg; do
		[[ -n "$pkg" ]] && uninstall_args+=("$pkg")
	done < <(select_uninstall_args "$ostree_pkg_list")
	if [[ ${#uninstall_args[@]} -gt 0 ]]; then

		# Manually run preuninstall phase
		# For Kata this is primarily SELinux module removal for osc_monitor
		for pkg in "${uninstall_args[@]}"; do
			# Get the list of /etc files to remove before uninstalling
			# grep exits 1 when a package ships no CRI-O drop-ins (most
			# do not), and rpm -ql exits non-zero for a version that
			# is not in the booted rpmdb; keep either from failing
			# the pipeline under set -o pipefail
			{ chroot /host rpm -ql "$pkg" 2>/dev/null || true; } | { grep "^/etc/crio/crio.conf.d" || true; } | while read -r file; do
				rm -f "/host$file"
			done

			# Note: preuninstall scriptlets are not run here - the
			# extension image (and its RPM files) is not extracted
			# during uninstall, so there is nothing to extract them
			# from. The /etc cleanup above covers the CRI-O drop-ins.
		done

		# Run actual uninstall phase
		chroot /host /bin/bash -c "rpm-ostree uninstall ${uninstall_args[*]}"
	else
		# Packages are no longer tracked by rpm-ostree — a prior run already
		# staged the removal and cleaned up CRI-O config. This happens when
		# CRI-O restart killed this pod before the status label was set.
		echo "No kata packages tracked in rpm-ostree deployments; uninstall already staged"
		set_status_uninstalled
		sleep infinity
	fi

	# Mark the node before restarting CRI-O: the restart terminates all
	# containers on the node (including this pod), so anything after it
	# is best-effort. On the next pod restart the rpm-ostree check above
	# will detect the staged removal and exit cleanly.
	set_status_uninstalled
	echo "Uninstallation complete on node ${NODE_NAME}, restarting CRI-O"

	# Restart CRI-O to drop the removed runtime configuration (same reason as
	# install: reload does not rebuild the internal OCI handler map).
	chroot /host systemctl restart crio
	# Sleep to prevent pod restart while staged RPM removal awaits next reboot.
	sleep infinity
}

# get_node_platform
# Reads the node's RHEL platform (el9/el10) from PLATFORM_ID in
# /host/etc/os-release. PLATFORM_ID is the authoritative indicator of the
# node's OS base; it selects the extension image env var and the
# release-payload tag matching this node.
get_node_platform() {
	local platform_id

	platform_id="$(sed -n 's/^PLATFORM_ID=//p' /host/etc/os-release 2>/dev/null | tr -d '"' || true)"
	echo "${platform_id#platform:}"
}

# get_node_extension_image
# Reads the rhel-coreos-extensions image reference from the node's current
# machine config. /etc/machine-config-daemon/currentconfig is part of the
# node's Ignition payload: it carries the exact container image references
# the node was provisioned with, including baseOSExtensionsContainerImage.
# On MCO-managed clusters the machine-config-daemon maintains it; on hosted
# control plane clusters (ROSA, ARO, self-managed HyperShift, ROKS) it is
# baked in at provisioning, and hosted clusters update OS images by
# replacing nodes, so it always reflects the running OS. Unlike
# version-based resolution it is node-local ground truth: no version
# detection, no payload pull, no registry or Cincinnati access, and it
# stays correct under control-plane/worker version skew by construction.
get_node_extension_image() {
	local cfg=/host/etc/machine-config-daemon/currentconfig
	local image

	[[ -r "${cfg}" ]] || return 1

	# jq comes from the node's OS (via chroot), the same pattern used
	# elsewhere in this script for rpm-ostree status parsing.
	image="$(chroot /host jq -r '.spec.baseOSExtensionsContainerImage // empty' /etc/machine-config-daemon/currentconfig 2>/dev/null)" || return 1
	[[ -n "${image//[[:space:]]/}" ]] || return 1

	echo "${image}"
}

# Node annotation overrides. Annotations rather than labels because label
# values cannot hold image references (63 characters, restricted charset).
# kataconfiguration.openshift.io/extension-image         - image override
# kataconfiguration.openshift.io/extension-image-version - version override
# A failed API read is an error, not an absent annotation: an override may
# exist that could not be seen. Callers must stop on failure; the
# DaemonSet restarts this pod and retries.
get_node_extension_image_override() {
	kubectl get "nodes/${NODE_NAME}" \
		-o jsonpath='{.metadata.annotations.kataconfiguration\.openshift\.io/extension-image}' 2>/dev/null
}

get_node_extension_version_override() {
	kubectl get "nodes/${NODE_NAME}" \
		-o jsonpath='{.metadata.annotations.kataconfiguration\.openshift\.io/extension-image-version}' 2>/dev/null
}

# get_worker_openshift_version reads the OCP version of this worker node.
# Tries the IBM Cloud / ROKS worker-version node label, then falls back
# to the node's own os-release. Returns e.g. "4.22.22", or nothing when
# no full major.minor.patch version is available.
get_worker_openshift_version() {
	local raw_version=""
	local provider="${CLOUD_PROVIDER:-}"

	# Only IBM Cloud / ROKS has a documented worker-version node label;
	# elsewhere os-release usually carries only major.minor, so this
	# effectively resolves on IBM Cloud only.
	case "${provider}" in
	ibmcloud)
		raw_version="$(kubectl get "nodes/${NODE_NAME}" \
			-o jsonpath='{.metadata.labels.ibm-cloud\.kubernetes\.io/worker-version}' 2>/dev/null || true)"
		;;
	esac

	# A major.minor value like "5.0" cannot be resolved to a release
	# payload tag; drop it so the remaining sources (os-release below)
	# are still consulted instead of producing a confusing oc failure
	if [[ -n "${raw_version//[[:space:]]/}" && ! "${raw_version%%_*}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
		echo "get_worker_openshift_version: '${raw_version}' is not a full major.minor.patch; ignoring" >&2
		raw_version=""
	fi

	# 4. From the node's os-release (only if it carries a full
	# major.minor.patch)
	if [[ -z "${raw_version//[[:space:]]/}" && -f /host/etc/os-release ]]; then
		local os_version
		os_version="$(sed -n 's/^OPENSHIFT_VERSION=//p' /host/etc/os-release | tr -d '"' || true)"
		if [[ "${os_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
			raw_version="$os_version"
		elif [[ -n "${os_version}" ]]; then
			echo "get_worker_openshift_version: OPENSHIFT_VERSION='${os_version}' is major.minor only; cannot use it to resolve a release payload" >&2
		fi
	fi

	# Strip any suffix (e.g., "4.20.44_openshift" -> "4.20.44")
	local version="${raw_version%%_*}"
	if [[ -n "${version//[[:space:]]/}" ]]; then
		echo "${version}"
	fi
}

# resolve_extension_from_payload VERSION PLATFORM
# Resolves the extension image for the given OCP version and RHEL
# platform from that version's release payload. Prints the image
# reference on success.
resolve_extension_from_payload() {
	local version="$1" platform="$2"

	# Map platform to the extension tag
	local tag
	case "${platform}" in
	el9)  tag="rhel-coreos-extensions" ;;
	el10) tag="rhel-coreos-10-extensions" ;;
	*)    echo "resolve_extension_from_payload: unsupported platform '${platform}'" >&2; return 1 ;;
	esac

	local arch payload image
	arch=$(chroot /host uname -m)
	payload="quay.io/openshift-release-dev/ocp-release:${version}-${arch}"
	if ! image="$(oc adm release info -a /tmp/regauth/auth.json --image-for "$tag" "$payload" 2>/dev/null)"; then
		echo "resolve_extension_from_payload: could not resolve '$tag' from ${payload}" >&2
		return 1
	fi
	[[ -n "${image//[[:space:]]/}" ]] || return 1

	echo "$image"
}

# Extension image resolution, most trusted source first:
#
#   1. EXTENSION_IMAGE / EXTENSION_IMAGE_EL10 env vars - user overrides
#      set on the controller-manager (EXTENSION_IMAGE_OVERRIDE /
#      EXTENSION_IMAGE_EL10_OVERRIDE) and propagated by the operator
#   2. Node annotations - per-node override of the image
#      (extension-image) or of the version to compute it from
#      (extension-image-version)
#   3. The node's machine config
#      (/etc/machine-config-daemon/currentconfig) - node-local ground
#      truth, correct under version skew by construction
#   4. Version heuristics - the IBM Cloud / ROKS worker-version label,
#      then os-release - resolving the matching image from that version's
#      release payload
#
# Failures of explicit inputs (tiers 1 and 2) are fatal; failures of the
# node-local and heuristic tiers (3 and 4) fall through to the next tier.
rpm-extensions() {
	local extension_image=""
	local image_source=""
	local platform

	platform="$(get_node_platform)"
	if [[ -n "${platform}" ]]; then
		echo "Node platform: ${platform}"
	else
		echo "WARNING: cannot determine node platform (PLATFORM_ID missing from /host/etc/os-release)" >&2
	fi

	# Tier 1: env overrides propagated by the operator (user-provided)
	local env_override=""
	case "${platform:-}" in
	el9)  env_override="${EXTENSION_IMAGE:-}" ;;
	el10) env_override="${EXTENSION_IMAGE_EL10:-}" ;;
	*)
		# Unknown platform: a single unambiguous override is still
		# usable; two set overrides are not.
		if [[ -n "${EXTENSION_IMAGE:-}" && -n "${EXTENSION_IMAGE_EL10:-}" ]]; then
			echo "ERROR: node platform unknown and both EXTENSION_IMAGE and EXTENSION_IMAGE_EL10 are set; cannot select one." >&2
			exit 1
		fi
		env_override="${EXTENSION_IMAGE:-}${EXTENSION_IMAGE_EL10:-}"
		;;
	esac
	if [[ -n "${env_override}" ]]; then
		echo "Using extension image override: ${env_override}"
		extension_image="${env_override}"
		image_source="env-override"
	fi

	# Tier 2: per-node annotation overrides
	if [[ -z "${extension_image}" ]]; then
		local image_override
		if ! image_override="$(get_node_extension_image_override)"; then
			echo "ERROR: cannot read the extension-image annotation of node ${NODE_NAME}; an override may exist that could not be seen" >&2
			exit 1
		fi
		if [[ -n "${image_override//[[:space:]]/}" ]]; then
			echo "Using node extension image annotation: ${image_override}"
			extension_image="${image_override}"
			image_source="annotation"
		else
			local version_override
			if ! version_override="$(get_node_extension_version_override)"; then
				echo "ERROR: cannot read the extension-image-version annotation of node ${NODE_NAME}; an override may exist that could not be seen" >&2
				exit 1
			fi
			if [[ -n "${version_override//[[:space:]]/}" ]]; then
				# Explicit user input: a resolution failure is fatal.
				if [[ -z "${platform}" ]]; then
					echo "ERROR: extension-image-version annotation is set but the node platform is unknown" >&2
					exit 1
				fi
				echo "Resolving extension image from version annotation ${version_override} (${platform})..."
				if ! extension_image="$(resolve_extension_from_payload "${version_override}" "${platform}")"; then
					echo "ERROR: could not resolve extension image from version annotation ${version_override}" >&2
					exit 1
				fi
				echo "Annotation-resolved extension image: ${extension_image}"
				image_source="annotation-version"
			fi
		fi
	fi

	# Tier 3: the node's own machine config
	if [[ -z "${extension_image}" ]]; then
		if extension_image="$(get_node_extension_image)"; then
			echo "Using node machine-config extension image for ${platform:-unknown platform}: ${extension_image}"
			image_source="machine-config"
		else
			echo "Node machine config unusable; falling back to version-based resolution" >&2
		fi
	fi

	# Tier 4: version heuristics (IBM Cloud worker-version label, os-release)
	if [[ -z "${extension_image}" ]]; then
		local version
		version="$(get_worker_openshift_version)"
		if [[ -n "${version}" ]]; then
			if [[ -z "${platform}" ]]; then
				echo "ERROR: worker version ${version} found but the node platform is unknown; cannot map it to an extension image tag" >&2
				exit 1
			fi
			echo "Resolving extension image for worker ${NODE_NAME} (version ${version}, ${platform})..."
			extension_image="$(resolve_extension_from_payload "${version}" "${platform}" || true)"
			if [[ -n "${extension_image}" ]]; then
				echo "Worker-resolved extension image: ${extension_image}"
				image_source="worker-version"
			fi
		else
			echo "Worker version not discoverable; skipping worker-side resolution" >&2
		fi
	fi

	if [[ -z "${extension_image}" ]]; then
		echo "ERROR: no extension image available for ${platform:-unknown platform}: no override set, no usable machine config, and version-based resolution failed" >&2
		exit 1
	fi

	mkdir -p "/usr/share/rpm-ostree"
	# The subshell makes extraction failures catchable (the extraction
	# helpers exit on error).
	if ! ( extract_container_image "$extension_image" "/usr/share/rpm-ostree" "/usr/share" "/tmp/regauth/auth.json" ); then
		# A machine-config reference can be unusable (e.g. a garbage-
		# collected nightly payload image); fall back to worker-version
		# resolution, which is what tier 4 would have provided.
		if [[ "${image_source}" != "machine-config" ]]; then
			echo "ERROR: cannot extract ${extension_image}" >&2
			exit 1
		fi
		local fallback_version
		fallback_version="$(get_worker_openshift_version)"
		if [[ -z "${fallback_version}" || -z "${platform}" ]]; then
			echo "ERROR: cannot extract the machine-config image ${extension_image} and no usable worker version/platform to fall back to" >&2
			exit 1
		fi
		echo "Machine-config image ${extension_image} is not usable; falling back to worker-version resolution (${fallback_version}, ${platform})" >&2
		extension_image="$(resolve_extension_from_payload "${fallback_version}" "${platform}")" || {
			echo "ERROR: fallback resolution failed for version ${fallback_version}" >&2
			exit 1
		}
		( extract_container_image "$extension_image" "/usr/share/rpm-ostree" "/usr/share" "/tmp/regauth/auth.json" ) || {
			echo "ERROR: cannot extract fallback image ${extension_image}" >&2
			exit 1
		}
	fi
}

main() {
	[[ -z "${NODE_NAME:-}" ]] && {
		echo "ERROR: NODE_NAME env var must be set."
		exit 1
	}

	#[[ -z "${LOG_LEVEL}" ]] || {
	#        echo "ERROR: LOG_LEVEL env var must be set."
	#        exit 1
	#}

	[[ -z "${CLI_IMAGE:-}" ]] && {
		echo "ERROR: CLI_IMAGE env var must be set."
		exit 1
	}

	# EXTENSION_IMAGE / EXTENSION_IMAGE_EL10 are optional user overrides;
	# when unset, rpm-extensions resolves the image on the node (machine
	# config, then version-based payload resolution).

	local action="${1:-}"

	case "$action" in
	install)
		client_tools

		rpm-extensions

		#/osc-log-level.sh "$action" "$LOG_LEVEL"

		install_kata

		# Install addon artifacts, if ADDON_IMAGE is present
		[ -n "${ADDON_IMAGE:-}" ] && /scripts/osc-kata-addons-install.sh install

		kata_version=$(chroot /host rpm -q kata-containers 2>/dev/null || echo "unknown")
		echo "Installation complete on node ${NODE_NAME} (kata-containers: ${kata_version})"
		sleep infinity
		;;
	uninstall)
		client_tools

		#/osc-log-level.sh "$action"

		# Call addon uninstaller if configured
		[ -n "${ADDON_IMAGE:-}" ] && /scripts/osc-kata-addons-install.sh uninstall

		uninstall_kata
		;;
	*)
		echo "Usage: $0 {install|uninstall}"
		exit 1
		;;
	esac
}

# Call main with the argument passed to the script
main "$@"
