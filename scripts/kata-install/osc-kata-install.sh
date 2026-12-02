#!/bin/bash

# TODO: Use Envars for path and code dependant variables in the script

# include common functions from lib.sh
# shellcheck source=/dev/null
source "$(dirname "$0")"/lib.sh

set -euo pipefail

ARCH=$(chroot /host uname -m)

case "$ARCH" in
    x86_64|aarch64)
        PACKAGES="binutils binutils-gold capstone daxctl-libs edk2-ovmf elfutils-debuginfod-client ipxe-roms-qemu kata-containers libfdt libpmem libpng librdmacm libslirp ndctl-libs pixman qemu-img qemu-kvm-common qemu-kvm-core seabios-bin seavgabios-bin virtiofsd"
        ;;

    s390x)
        PACKAGES="capstone kata-containers libfdt libpng pixman qemu-img qemu-kvm-common qemu-kvm-core virtiofsd"
        ;;

    *)
        echo "ERROR: unsupported architecture: $ARCH" >&2
        exit 1
        ;;
esac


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

install_kata() {
	# Compares installed and available package versions. If any packages need
	# installing or upgrading, stages them with rpm-ostree install then applies
	# live with rpm-ostree apply-live --allow-replacement so changes take effect
	# immediately without a node reboot. rpm-ostree cannot upgrade local layered
	# packages in-place, so outdated versions are uninstalled first.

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
	local available_rpms=()

	for package in $PACKAGES; do
		rpm_path=$(find /usr/share/rpm-ostree/extensions/ -maxdepth 1 -type f -name "${package}-*.rpm" 2>/dev/null | head -n1)
		[[ -z "$rpm_path" ]] && continue
		available_rpms+=("$rpm_path")
		available_version=$(rpm -qp "$rpm_path")
		installed_version=$(chroot /host rpm -q "$package" 2>/dev/null || true)

		# If the package is not installed rpm -q gives back an error message instead of the package name
		if [[ "$installed_version" == "$package-"* ]]; then
			if [[ "$installed_version" != "$available_version" ]]; then
				echo "$package is outdated: $installed_version -> $available_version"
				uninstall_list+=("$package")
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
			echo "Packages live but absent from rpm-ostree deployments; re-staging all extension packages"
			install_rpms=("${available_rpms[@]}")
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

	# Record installed extension packages for uninstallation
	mkdir -p /host/etc/sandboxed-containers
	local recorded_pkgs=()
	for rpm_path in "${available_rpms[@]}"; do
		local pkg_name
		pkg_name="$(rpm -qp --qf "%{NAME}" "$rpm_path" 2>/dev/null || true)"
		[[ -n "$pkg_name" ]] && recorded_pkgs+=("$pkg_name")
	done
	if [[ ${#recorded_pkgs[@]} -gt 0 ]]; then
		printf "%s\n" "${recorded_pkgs[@]}" | sort -u > /host/etc/sandboxed-containers/installed-packages.list
	fi

	# Post-install verification and repair. If a prior run completed
	# rpm-ostree install but crashed before finishing post-install steps
	# (/etc extraction, scriptlets, CRI-O restart), the packages look
	# installed but the node is half-configured. Each check is idempotent.
	local needs_crio_restart="$fresh_install"

	# Ensure /etc files from RPMs are in place (CRI-O drop-in configs).
	# On fresh install these were just extracted above; this catches the
	# case where a prior run crashed before /etc extraction completed.
	for rpm_path in "${available_rpms[@]}"; do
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
	for rpm_path in "${available_rpms[@]}"; do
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
		for phase in postinstall posttrans; do
			for rpm_path in "${available_rpms[@]}"; do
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
	if ! ostree_pkg_list=$(chroot /host bash -c '
		set -o pipefail
		rpm-ostree status --json | jq -r "[.deployments[] |
		  ((.\"requested-packages\" // []) + (.\"requested-local-packages\" // []))[]]
		| .[]" 2>/dev/null
	'); then
		echo "Failed to inspect rpm-ostree deployments" >&2
		exit 1
	fi
	local extension_pkg_names=($PACKAGES)

	local recorded_pkg_list="/host/etc/sandboxed-containers/installed-packages.list"
	if [[ -f "$recorded_pkg_list" ]]; then
		mapfile -t recorded_pkg_names < <(grep -v '^[[:space:]]*$' "$recorded_pkg_list" 2>/dev/null || true)
		for pkg in "${recorded_pkg_names[@]}"; do
			extension_pkg_names+=("$pkg")
		done
	fi

	local uninstall_args=()
	for pkg in "${extension_pkg_names[@]}"; do
		echo "$ostree_pkg_list" | grep -xqF "$pkg" && uninstall_args+=("$pkg")
	done
	if [[ ${#uninstall_args[@]} -gt 0 ]]; then

		# Manually run preuninstall phase
		# For Kata this is primarily SELinux module removal for osc_monitor
		for pkg in "${uninstall_args[@]}"; do
			# Get the list of /etc files to remove before uninstalling
			chroot /host rpm -ql "$pkg" 2>/dev/null | grep "^/etc/crio/crio.conf.d" | while read -r file; do
				rm -f "/host$file"
			done

			# Extract and run the preuninstall scriptlet with $1=0 (package removal)
			rpm_path=$(find /usr/share/rpm-ostree/extensions/ -maxdepth 1 -type f -name "${pkg}-*.rpm" 2>/dev/null | head -n1)
			if [[ -n "$rpm_path" ]]; then
				scriptlet="$(extract_scriptlet preuninstall "$rpm_path" 0)"
				[[ -n "$scriptlet" ]] && chroot /host /bin/sh -c "$scriptlet"
			fi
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

	# Clean up recorded package list
	rm -f /host/etc/sandboxed-containers/installed-packages.list

	# Restart CRI-O to drop the removed runtime configuration (same reason as
	# install: reload does not rebuild the internal OCI handler map).
	chroot /host systemctl restart crio
	# Sleep to prevent pod restart while staged RPM removal awaits next reboot.
	sleep infinity
}

get_cloud_provider() {
	echo "${CLOUD_PROVIDER:-}"
}

# Reads worker version label and extracts the OpenShift version across cloud providers.
# Supports AWS (ROSA/IPI), Azure (ARO/IPI), IBM Cloud (ROKS), GCP (OSD), and bare-metal/vSphere.
get_worker_node_version() {
	local raw_version=""
	local provider="${CLOUD_PROVIDER:-}"

	# 1. Check cloud-specific & managed cluster node labels in priority order
	case "${provider}" in
	aws)
		raw_version="$(kubectl get "nodes/${NODE_NAME}" \
			-o jsonpath='{.metadata.labels.rosa\.openshift\.io/version}' 2>/dev/null || true)"
		;;
	azure)
		raw_version="$(kubectl get "nodes/${NODE_NAME}" \
			-o jsonpath='{.metadata.labels.aro\.openshift\.io/version}' 2>/dev/null || true)"
		if [[ -z "${raw_version//[[:space:]]/}" ]]; then
			raw_version="$(kubectl get "nodes/${NODE_NAME}" \
				-o jsonpath='{.metadata.labels.azure\.openshift\.io/version}' 2>/dev/null || true)"
		fi
		;;
	ibmcloud)
		raw_version="$(kubectl get "nodes/${NODE_NAME}" \
			-o jsonpath='{.metadata.labels.ibm-cloud\.kubernetes\.io/worker-version}' 2>/dev/null || true)"
		;;
	esac

	# 2. Check universal managed OpenShift label (ROSA, ARO, OSD on GCP)
	if [[ -z "${raw_version//[[:space:]]/}" ]]; then
		raw_version="$(kubectl get "nodes/${NODE_NAME}" \
			-o jsonpath='{.metadata.labels.managed\.openshift\.com/version}' 2>/dev/null || true)"
	fi

	# 3. Check any provider-specific labels if CLOUD_PROVIDER was unset or provider-specific query returned empty
	if [[ -z "${raw_version//[[:space:]]/}" ]]; then
		raw_version="$(kubectl get "nodes/${NODE_NAME}" \
			-o jsonpath='{.metadata.labels.ibm-cloud\.kubernetes\.io/worker-version}' 2>/dev/null || true)"
	fi
	if [[ -z "${raw_version//[[:space:]]/}" ]]; then
		raw_version="$(kubectl get "nodes/${NODE_NAME}" \
			-o jsonpath='{.metadata.labels.rosa\.openshift\.io/version}' 2>/dev/null || true)"
	fi
	if [[ -z "${raw_version//[[:space:]]/}" ]]; then
		raw_version="$(kubectl get "nodes/${NODE_NAME}" \
			-o jsonpath='{.metadata.labels.aro\.openshift\.io/version}' 2>/dev/null || true)"
	fi

	# 4. Try standard OpenShift node OS version label
	if [[ -z "${raw_version//[[:space:]]/}" ]]; then
		raw_version="$(kubectl get "nodes/${NODE_NAME}" \
			-o jsonpath='{.metadata.labels.node\.openshift\.io/os-version}' 2>/dev/null || true)"
	fi

	if [[ -n "${raw_version//[[:space:]]/}" ]]; then
		# Extract version prefix before underscore (e.g. 4.20.44_openshift -> 4.20.44)
		local version="${raw_version%%_*}"
		echo "${version}"
	fi
}

parse_image_reference() {
	local json_file="$1"
	local tag_pattern="$2"
	if command -v python3 >/dev/null 2>&1; then
		python3 -c '
import json, sys, fnmatch
pattern = sys.argv[2]
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
    tags = data.get("spec", {}).get("tags", [])
    # 1. Exact match
    for tag in tags:
        if tag.get("name") == pattern:
            print(tag.get("from", {}).get("name", ""))
            sys.exit(0)
    # 2. Glob / wildcard match (e.g. *-extensions)
    for tag in tags:
        if fnmatch.fnmatch(tag.get("name", ""), pattern):
            print(tag.get("from", {}).get("name", ""))
            sys.exit(0)
except Exception:
    pass
' "$json_file" "$tag_pattern" 2>/dev/null || true
	fi
}

parse_os_version_from_config() {
	if command -v python3 >/dev/null 2>&1; then
		python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    labels = data.get("config", {}).get("Labels", {}) or {}
    ver = labels.get("org.opencontainers.image.version") or labels.get("version") or ""
    print(ver)
except Exception:
    pass
' 2>/dev/null || true
	fi
}

resolve_extension_image_from_payload() {
	local payload_ref="$1"
	local expected_os_ver="${2:-}"
	local auth_file="${3:-}"

	local work_dir
	work_dir="$(mktemp -d)"

	local skopeo_cmd="skopeo copy --remove-signatures"
	if [[ -n "$auth_file" && -f "$auth_file" ]]; then
		skopeo_cmd+=" --authfile ${auth_file}"
	fi

	if ! $skopeo_cmd "docker://${payload_ref}" "dir:${work_dir}/rel" >/dev/null 2>&1; then
		rm -rf "$work_dir"
		return 1
	fi

	local ir_file="${work_dir}/image-references.json"
	for layer in "${work_dir}"/rel/*; do
		[[ "$layer" == *manifest.json || "$layer" == *version ]] && continue
		if tar -tf "$layer" 2>/dev/null | grep -q 'release-manifests/image-references'; then
			tar -xOf "$layer" release-manifests/image-references > "$ir_file" 2>/dev/null || true
			break
		fi
	done

	if [[ ! -s "$ir_file" ]]; then
		rm -rf "$work_dir"
		return 1
	fi

	local ext_image=""
	local rhel_coreos_image
	local target_tag="rhel-coreos-extensions"
	if [[ -n "${expected_os_ver:-}" && "$expected_os_ver" =~ ^(10|500) ]]; then
		target_tag="rhel-coreos-10-extensions"
	fi

	ext_image="$(parse_image_reference "$ir_file" "$target_tag")"

	rhel_coreos_image="$(parse_image_reference "$ir_file" "rhel-coreos")"

	if [[ -z "$ext_image" ]]; then
		rm -rf "$work_dir"
		return 1
	fi

	# If expected OS version is given and rhel-coreos image is present, verify OS version match
	if [[ -n "$expected_os_ver" && -n "$rhel_coreos_image" ]]; then
		local inspect_cmd="skopeo inspect --config"
		if [[ -n "$auth_file" && -f "$auth_file" ]]; then
			inspect_cmd+=" --authfile ${auth_file}"
		fi

		local payload_os_ver
		payload_os_ver="$($inspect_cmd "docker://${rhel_coreos_image}" 2>/dev/null | parse_os_version_from_config || true)"

		if [[ -z "$payload_os_ver" || "$payload_os_ver" != "$expected_os_ver" ]]; then
			echo "Payload OS version (${payload_os_ver:-unknown}) does not match node OS version (${expected_os_ver}); skipping candidate ${payload_ref}" >&2
			rm -rf "$work_dir"
			return 1
		else
			echo "Payload OS version (${payload_os_ver}) matches node OS version (${expected_os_ver})" >&2
		fi
	fi

	rm -rf "$work_dir"
	echo "$ext_image"
	return 0
}

rpm-extensions() {
	local extension_image=""
	local node_os_version=""

	if [[ -f /host/etc/os-release ]]; then
		node_os_version="$(grep '^OSTREE_VERSION=' /host/etc/os-release 2>/dev/null | cut -d"'" -f2 | tr -d '\"' || true)"
		if [[ -z "$node_os_version" ]]; then
			node_os_version="$(grep '^VERSION_ID=' /host/etc/os-release 2>/dev/null | cut -d"=" -f2 | tr -d '\"' || true)"
		fi
	fi

	echo "Resolving extension image (node: ${NODE_NAME}, arch: ${ARCH}, os: ${node_os_version:-unknown})..."

	local worker_version
	worker_version="$(get_worker_node_version)"

	local auth_json="/tmp/regauth/auth.json"
	if [[ ! -f "$auth_json" && -f "/host/root/.docker/config.json" ]]; then
		auth_json="/host/root/.docker/config.json"
	elif [[ ! -f "$auth_json" && -f "/root/.config/containers/auth.json" ]]; then
		auth_json="/root/.config/containers/auth.json"
	fi

	# 0. Check for explicit extension image override
	if [[ "${EXTENSION_IMAGE_OVERRIDE:-false}" == "true" ]]; then
		echo "Explicit extension image override configured: ${EXTENSION_IMAGE}"
		extension_image="${EXTENSION_IMAGE}"
	else
		# 1. Try candidate from worker node version if available
		if [[ -n "$worker_version" ]]; then
			local candidate_payload="quay.io/openshift-release-dev/ocp-release:${worker_version}-${ARCH}"
			echo "Attempting resolution from worker release payload candidate: ${candidate_payload}"
			extension_image="$(resolve_extension_image_from_payload "$candidate_payload" "$node_os_version" "$auth_json" || true)"
		fi

		# 2. Try candidate from cluster RELEASE_IMAGE if candidate 1 did not resolve or match
		if [[ -z "$extension_image" && -n "${RELEASE_IMAGE:-}" ]]; then
			echo "Attempting resolution from cluster release payload: ${RELEASE_IMAGE}"
			extension_image="$(resolve_extension_image_from_payload "${RELEASE_IMAGE}" "$node_os_version" "$auth_json" || true)"
		fi

		# 3. Fallback to operator default EXTENSION_IMAGE if neither candidate could be verified,
		# but fail if RELEASE_IMAGE failed OS verification when node OS version is strictly known.
		if [[ -z "$extension_image" ]]; then
			if [[ -n "${RELEASE_IMAGE:-}" && -n "$node_os_version" ]]; then
				echo "ERROR: Could not resolve extension image matching node OS version (${node_os_version}) from release payload (${RELEASE_IMAGE})" >&2
				exit 1
			fi
			echo "Falling back to operator default EXTENSION_IMAGE: ${EXTENSION_IMAGE}"
			extension_image="${EXTENSION_IMAGE}"
		fi
	fi

	echo "Using extension image: ${extension_image}"
	mkdir -p "/usr/share/rpm-ostree/extensions"
	extract_container_image "$extension_image" "/usr/share/rpm-ostree/extensions" "/usr/share/rpm-ostree" "$auth_json"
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

	[[ -z "${EXTENSION_IMAGE:-}" ]] && {
		echo "ERROR: EXTENSION_IMAGE env var must be set."
		exit 1
	}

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
