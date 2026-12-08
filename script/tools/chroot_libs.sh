#!/bin/bash
# yum_conf

root_path="/usr1/openeuler"
lock_file="/var/lock/openeuler-os-build.lock"

# root_path is shared by all jobs on this machine, hold a lock so that two
# builds never remove or mount over the same directory
function chroot_lock()
{
	mkdir -p "$(dirname ${lock_file})"
	exec 9>"${lock_file}"
	if ! flock -n 9;then
		echo "[ERROR] another build is running on this machine. [lock]:${lock_file}"
		exit 1
	fi
}

# unmount the directories bind mounted by chroot_init, they are left behind
# when the previous build was killed before chroot_clean
function chroot_umount()
{
	local target
	for target in dev/pts dev/shm dev proc sys
	do
		mountpoint -q "${root_path}/${target}" || continue
		# sysfs and procfs do not support forced unmount, use lazy unmount
		if ! umount -l "${root_path}/${target}";then
			echo "[ERROR] umount ${root_path}/${target} failed."
			return 1
		fi
	done
	return 0
}

function chroot_init()
{
	chroot_lock

	# the leftover mounts must be removed first, otherwise the rm -rf below
	# would walk into the host /dev, /proc and /sys
	if [ -d ${root_path} ];then
		chroot_umount || exit 1
		# --one-file-system: never cross into a mount point
		rm -rf --one-file-system ${root_path}
	fi
	mkdir -p ${root_path}

	# clean up the mounts even if the build is aborted
	trap chroot_clean EXIT
	
	yum install lsof -y
	if ! command -v lsof > /dev/null;then
		echo "[ERROR] lsof not found, please install it before building."
		exit 1
	fi
	yum install -c ${yum_conf} --installroot=${root_path} -y pigz expect wget bash \
		vim grep patch tar gzip bzip2 openssh-clients yum perl createrepo_c \
		dnf-utils git -x glibc32

	mkdir -m 755 -p ${root_path}/dev/pts
	test -d ${root_path}/dev/shm || rm -f ${root_path}/dev/shm
	mkdir -m 755 -p ${root_path}/dev/shm
	mount --bind /dev ${root_path}/dev/
	while read com file mode arg
	do
		rm -f ${root_path}/dev/$file
		if [[ $com = ln ]];then
			ln -s $arg ${root_path}/dev/$file
	    		continue
		fi
		$com -m $mode ${root_path}/dev/$file $arg
	done << DEVLIST
	mknod null    666 c 1 3
	mknod zero    666 c 1 5
	mknod full    622 c 1 7
	mknod random  666 c 1 8
	mknod urandom 644 c 1 9
	mknod tty     666 c 5 0
	mknod ptmx    666 c 5 2
	mknod loop-control 600 c 10 237
	mknod loop0   640 b 7 0
	mknod loop1   640 b 7 1
	mknod loop2   640 b 7 2
	mknod loop3   640 b 7 3
	ln    fd      777 /proc/self/fd
	ln    stdin   777 fd/0
	ln    stdout  777 fd/1
	ln    stderr  777 fd/2
DEVLIST
	
	mount -n -tdevpts -omode=0620,gid=5 none ${root_path}/dev/pts
	mkdir -p ${root_path}/proc ${root_path}/sys
	mount --bind /sys ${root_path}/sys
	mount --bind /proc ${root_path}/proc
	
	cp make_docker.sh "${root_path}/home/"
	cp "/etc/resolv.conf" "${root_path}/etc/"
	rm -f "${root_path}/etc/yum.repos.d"/*
	cp "${yum_conf}" "${root_path}/etc/yum.repos.d/"
}

function chroot_clean()
{
	if [ ! -d "${root_path}" ];then
		return 0
	fi

	for openeuler_pid in $(lsof 2>/dev/null | grep "${root_path}" | awk '{print $2}')
	do
		kill -9 "${openeuler_pid}"
	done

	# never rm -rf while something below root_path is still mounted
	if ! chroot_umount;then
		echo "[ERROR] clean ${root_path} failed, please check:"
		mount | grep "${root_path}"
		return 1
	fi
	rm -rf --one-file-system ${root_path}
}

function chroot_run()
{
	chroot_init
	chroot "${root_path}" /bin/bash --login -c "$@"
	chroot_clean
}
