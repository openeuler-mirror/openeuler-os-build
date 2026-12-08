#!/bin/bash
# --------------------------------------------------------------------------------------------------------------------
# Author: wangchong
# Copyright Huawei Technologies Co., Ltd. 2010-2018. All rights reserved.
# Decription: Create an UPDATE directory to add, delete, update, check and publish package binaries
# Function introduction and use method:
# 1. copy_rpm: create update directory and add binary rpm of package
#    Usage: bash pkg_rpm_update.sh "create" <project> <update_dir> <source_ip> <release_ip> <ssh_key> <pkglist>
# 2. del_pkg_rpm: delete binary rpm of package in the update directory
#    Usage: bash pkg_rpm_update.sh "del_pkg_rpm" <project> <update_dir> <source_ip> <release_ip> <ssh_key> <pkglist>
# 3. update_rpm: update binary rpm of package in the update directory
#    Usage: bash pkg_rpm_update.sh "update" <project> <update_dir> <source_ip> <release_ip> <ssh_key> <pkglist>
# 4. del_update_dir: delete update directory
#    Usage: bash pkg_rpm_update.sh "del_update_dir" <project> <update_dir> <source_ip> <release_ip> <ssh_key> <pkglist>
# 5. release_rpm: release binary rpm of package in the update directory
#    Usage: bash pkg_rpm_update.sh "release" <project> <update_dir> <source_ip> <release_ip> <ssh_key> <pkglist>
# --------------------------------------------------------------------------------------------------------------------

REPO_JOBS=3	# 元数据并行 arch 数：三个 arch 正好一波，workers 由目标机核数分摊
COPY_JOBS=4	# 下载/上传并行任务数

SCP_TIMEOUT="${SCP_TIMEOUT:-3600}"
case "${SCP_TIMEOUT}" in ''|0|*[!0-9]*) SCP_TIMEOUT=3600 ;; esac
# 发布端 rsync 的 -e 参数
RSYNC_SSH_OPT="-o BatchMode=yes -o StrictHostKeyChecking=yes -o LogLevel=ERROR -o ConnectTimeout=10"

# 同一 update_dir 的互斥锁
LOCK_TTL_MIN="${LOCK_TTL_MIN:-360}"	# 锁持有超过该分钟数视为残留
FORCE_UNLOCK="${FORCE_UNLOCK:-0}"	# 只清锁，不执行动作
SKIP_LOCK="${SKIP_LOCK:-1}"		# 默认禁用锁；Jenkins 并行构建时设 0 开启
LOCK_PATH=""
LOCK_DIR=""		# 本次运行要抢的锁目录

# [PROF] 打点：步骤/ssh/scp 耗时与退出汇总
PROF="${PROF:-0}"		# 默认关闭
PROF_LOG="${PROF_LOG:-${TMPDIR:-/tmp}/pkg_rpm_update.prof.log.$$}"
PROF_SLOW_MS="${PROF_SLOW_MS:-3000}"
case "${PROF_SLOW_MS}" in
	''|*[!0-9]*) PROF_SLOW_MS=3000 ;;
esac
[ ${#PROF_SLOW_MS} -le 9 ] || PROF_SLOW_MS=3000
PROF_TMP=""		# 本次运行的明细文件
PROF_T0=""		# 整轮开始时刻
PROF_CUR=""		# 当前步骤名
PROF_CUR_T0=""		# 当前步骤开始时刻

# must_step <函数名> [参数...]：执行并记录耗时，失败则退出
function must_step() {
	local name=$1 rc t0 dur prev_cur prev_t0
	shift
	if [ "${PROF}" = "1" ] && [ -n "${PROF_TMP}" ];then
		prev_cur="${PROF_CUR}"
		prev_t0="${PROF_CUR_T0}"
		t0=$(now_ms)
		PROF_CUR="${name}"
		PROF_CUR_T0=${t0}
		log_ts ">>> BEGIN  ${name}"
		"${name}" "$@"
		rc=$?
		dur=$(( $(now_ms) - t0 ))
		prof_rec "STEP" "${name}" "${dur}" "-"
		log_ts "<<< END    ${name}  耗时 $(fmt_ms ${dur})"
		PROF_CUR="${prev_cur}"
		PROF_CUR_T0="${prev_t0}"
	else
		"${name}" "$@"
		rc=$?
	fi
	if [ ${rc} -ne 0 ];then
		echo "error: 步骤 ${name} 失败(rc=${rc})，终止本轮构建"
		exit ${rc}
	fi
}

function now_ms() { date +%s%3N; }
function fmt_ms() {
	local v=$1
	case "${v}" in
		''|*[!0-9]*) v=0 ;;	# 非数字一律显示 0
	esac
	printf '%d.%03ds' $(( v / 1000 )) $(( v % 1000 ))
}
function log_ts() { [ "${PROF}" = "1" ] && printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S.%3N')" "$*" >&2; }

# 追加一条记录：<类型>\t<名字>\t<耗时ms>\t<明细>
function prof_rec() {
	[ "${PROF}" = "1" ] && [ -n "${PROF_TMP}" ] && printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "${PROF_TMP}" 2>/dev/null
	return 0
}

# 打点初始化
function prof_init() {
	[ "${PROF}" = "1" ] || return 0
	PROF_T0=$(now_ms 2>/dev/null)
	case "${PROF_T0}" in	# 非 GNU date 的 %3N 输出非数字，关掉打点
		''|*[!0-9]*)
			echo "[prof] 警告: date +%s%3N 不可用，本次运行关闭打点" >&2
			PROF=0
			return 0
			;;
	esac
	PROF_TMP=$(mktemp "${TMPDIR:-/tmp}/pkg_rpm_update.prof.XXXXXX" 2>/dev/null)
	if [ -z "${PROF_TMP}" ];then
		echo "[prof] 警告: 无法创建临时明细文件，本次运行关闭打点" >&2
		PROF=0
	fi
}

# 退出汇总
function prof_summary() {
	[ "${PROF}" = "1" ] || return 0
	[ -n "${BASHPID}" ] && [ "${BASHPID}" != "$$" ] && return 0	# 只在主 shell 汇总
	[ -n "${PROF_TMP}" ] || return 0				# 没初始化（--help、参数错误）：不打汇总
	local wall
	if [ -n "${PROF_CUR}" ];then	# 步骤内 exit：没有 END 行，按未完成补记
		prof_rec "STEP" "${PROF_CUR}" "$(( $(now_ms) - ${PROF_CUR_T0} ))" "(未完成)"
		PROF_CUR=""
	fi
	[ -s "${PROF_TMP}" ] || return 0	# 整段没产生记录：不建文件也不打汇总
	wall=$(( $(now_ms) - PROF_T0 ))
	local detail_ok=1
	if ! { : >> "${PROF_LOG}"; } 2>/dev/null || ! cat "${PROF_TMP}" >> "${PROF_LOG}" 2>/dev/null;then
		detail_ok=0	# 明细落盘失败只警告，stderr 汇总照旧
	fi
	if command -v awk >/dev/null 2>&1;then
		{
			echo ""
			echo "==================== PROF 汇总 ===================="
			echo "总墙钟: $(fmt_ms ${wall})    明细: ${PROF_LOG}"
			[ ${detail_ok} -eq 0 ] && echo "[prof] 警告: ${PROF_LOG} 不可写，明细未落盘"
			echo "---- 各步骤耗时 ----"
			awk -F'\t' '$1=="STEP"{m=($4=="-")?"":"  [未完成]";k=$2 m;n[k]++;t[k]+=$3} END{for(k in n) printf "%12.3fs  x%-2d %s\n", t[k]/1000, n[k], k}' "${PROF_TMP}" | sort -rn
			echo "---- 远程调用 ----"
			awk -F'\t' '$1=="SSH"{sn++;st+=$3} $1=="SCP"{pn++;pt+=$3} END{printf "ssh %d 次 / %.1fs    scp %d 次 / %.1fs\n", sn, st/1000, pn, pt/1000}' "${PROF_TMP}"
			echo "---- 最慢 5 次（耗时 / 类型 / 命令 / 步骤@目标）----"
			awk -F'\t' '$1=="SSH"||$1=="SCP"{printf "%9.3fs  %-3s  %-60s  %s\n", $3/1000, $1, substr($4,1,60), substr($2,1,90)}' "${PROF_TMP}" | sort -rn | head -5
			echo "==================================================="
		} >&2
	fi
	rm -f "${PROF_TMP}"
	PROF_TMP=""
}

# scp 包装：只加超时
function scp() {
	local t0="" dur rc
	[ "${PROF}" = "1" ] && [ -n "${PROF_TMP}" ] && t0=$(now_ms)
	timeout ${SCP_TIMEOUT} command scp "$@"
	rc=$?
	if [ -n "${t0}" ];then
		dur=$(( $(now_ms) - t0 ))
		prof_rec "SCP" "${PROF_CUR}" "${dur}" "args=$#"
		[ "${dur}" -ge "${PROF_SLOW_MS}" ] && log_ts "SLOW scp 耗时 $(fmt_ms ${dur})"
	fi
	return ${rc}
}

# usage
function usage() {
    cat << EOF
Usage: bash pkg_rpm_update.sh [action] [project] [update_dir] [source_ip] [release_ip] [ssh_key] [pkglist]

optional arguments:
    action       action method, include: create, del_pkg_rpm, update, del_update_dir and release
    project      project name, such as: openEuler-24.03-LTS:everything
    update_dir   update directory name
    source_ip    dailybuild server ip
    release_ip   release server ip
    ssh_key      ssh server key
    pkglist      package name list, such as: vim,gcc
EOF
}

# ssh exec cmd
function ssh_cmd() {
	local ip=$1 cmd=$2 ignore_error=$3 t0="" dur rc
	[ "${PROF}" = "1" ] && [ -n "${PROF_TMP}" ] && t0=$(now_ms)
	ssh -i ${ssh_key} ${ssh_str} root@${ip} "${cmd}"
	rc=$?
	if [ -n "${t0}" ];then
		dur=$(( $(now_ms) - t0 ))
		prof_rec "SSH" "${PROF_CUR}@${ip}" "${dur}" "${cmd}"
		[ "${dur}" -ge "${PROF_SLOW_MS}" ] && log_ts "SLOW ssh ${ip} 耗时 $(fmt_ms ${dur})"
	fi
	if [ ${rc} -ne 0 ];then
		echo "Error: exec cmd fail. [cmd]:${cmd}"
		if [[ "${ignore_error}" != "y" ]];then
			exit 1
		fi
	fi
	return ${rc}
}

# update repo data
function update_repodata() {
	local ip=$1
	local repo_path=$2
	local arch pid rc=0 tool cpus workers probe wopt=""
	local -a pids=()
	# 探测目标机的元数据工具与核数
	probe=$(ssh_cmd ${ip} "command -v createrepo_c >/dev/null 2>&1 && echo createrepo_c || echo createrepo; nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 8")
	tool=$(printf '%s\n' "${probe}" | sed -n '1p')
	case "${tool}" in
		createrepo|createrepo_c) : ;;
		*) tool=createrepo ;;
	esac
	cpus=$(printf '%s\n' "${probe}" | sed -n '2p' | tr -cd '0-9')
	[ -n "${cpus}" ] || cpus=8
	workers=$(( cpus / REPO_JOBS ))
	[ ${workers} -lt 4 ] && workers=4
	[ ${workers} -gt 32 ] && workers=32
	# --workers 只有 createrepo_c 支持，回退到经典 createrepo 时不能带
	if ssh_cmd ${ip} "${tool} --help 2>&1 | grep -q -- --workers" y;then
		wopt="--workers ${workers}"
	fi
	log_ts "[INFO] ${ip}:${repo_path} 重建元数据，${tool} ${wopt:-无并行}"
	for arch in ${arch_list[@]}
	do
		ssh_cmd ${ip} "cd ${repo_path} && if [ -d ${arch} ];then ${tool} --update -d ${arch} ${wopt};fi" &
		pids+=($!)
	done
	for pid in "${pids[@]}"
	do
		wait "${pid}" || rc=1
	done
	[ ${rc} -eq 0 ] || return 1
}

# install jq
function install_jq() {
	sudo yum install -y jq &>/dev/null
}

# install createrepo
function install_createrepo() {
	ssh_cmd ${source_ip} "if yum install -y createrepo_c >/dev/null 2>&1;then echo createrepo_c;else yum install -y createrepo >/dev/null 2>&1;echo createrepo;fi"
}

# Init json file
function init_json() {
	local cmd="if [ ! -s ${json_file_path} ];then echo '{' > ${json_file_path} && sed -i '/{/a\ \t\"update\":[\n\t],\n\t\"history\":[\n\t]\n}' ${json_file_path};fi"
	ssh_cmd ${source_ip} "${cmd}"
}

# 清理残留的尾逗号
function json_sanitize() {
	sed -i ':a;N;$!ba;s/,[[:space:]]*]/]/g;s/,[[:space:]]*}/}/g' "${json_file_name}"
}

# Insert the UPDATE directory name into the JSON file
function insert_dir() {
	local operation=$1
	jq --arg d "${update_dir}" --arg op "${operation}" '
		if ([.[$op][]? | .dir] | index($d)) then .
		else .[$op] = ([{"dir": $d}] + (.[$op] // [])) end' \
		"${json_file_name}" > "${json_file_name}.tmp" && mv -f "${json_file_name}.tmp" "${json_file_name}"
}

# Delete the UPDATE directory name in the JSON file
function delete_dir() {
	jq --arg d "${update_dir}" \
		'.update = ((.update // []) | map(select(.dir != $d))) | .history = ((.history // []) | map(select(.dir != $d)))' \
		"${json_file_name}" > "${json_file_name}.tmp" && mv -f "${json_file_name}.tmp" "${json_file_name}"
}

# Update the contents of the JSON file
function update_json_file() {
	case "${action}" in
		create|del_update_dir|release) : ;;
		*) return 0 ;;
	esac
	init_json
	rm -rf ${json_file_name}
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${json_file_path} ${work_path} || return 1
	json_sanitize
	case "${action}" in
		create)		insert_dir "update" || return 1 ;;
		del_update_dir)	delete_dir || return 1 ;;
		release)	delete_dir || return 1; insert_dir "history" || return 1 ;;
	esac
	scp -i ${ssh_key} ${ssh_str} ${json_file_name} root@${source_ip}:${json_file_path} || return 1
	rm -rf ${json_file_name}
}

# get project snapshot_id
function get_snapshot_id() {
	for i in {1..5}
	do
		snapshot_id_list=$(ccb select builds os_project=${project} build_type=full,incremental,specified status=201,202 published_status=4 --sort create_time:desc --size 10 -f snapshot_id | jq -r '.[]._source.snapshot_id' | awk '!a[$0]++')
		if [ "x${snapshot_id_list}" == "x" ];then
			if [ ${i} -eq 5 ];then
				echo "error: ccb select snapshot_id failed."
				exit 1
			else
				echo "error: ccb select snapshot_id failed, will try again."
			fi
		else
			break
		fi
	done
}

# search package commits
function save_pkg_commits(){
	local cmd="if [ ! -f "${commit_file_path}" ];then touch ${commit_file_path};fi"
	ssh_cmd ${source_ip} "${cmd}"
	rm -f ${commit_file_name}
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${commit_file_path} ${work_path} || return 1

	if [[ ${action} == "del_pkg_rpm" ]];then
		for pkg in ${pkglist[@]}
		do
			pkg_name=${pkg%%:*}
			sed -i "/^${pkg_name//./\\.}:/d" ${commit_file_name}
		done
	elif [[ ${action} == "create" ]] || [[ ${action} == "update" ]];then
		unset snapshot_id_list
		get_snapshot_id
		rm -f pkglist
		scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${pkglist_file_path} ${work_path} || return 1
		# 逐个 snapshot 查询 spec_commits
		local -A spec_commit_map=() wanted=()
		local pending pkg_name commit_id
		for pkg in ${pkglist[@]}
		do
			wanted[${pkg%%:*}]=1
		done
		pending=${#wanted[@]}
		for snapshot_id in ${snapshot_id_list[@]}
		do
			[ ${pending} -le 0 ] && break
			while IFS=$'\t' read -r pkg_name commit_id
			do
				[ -n "${pkg_name}" ] || continue
				[ -n "${wanted[$pkg_name]}" ] || continue
				[ -n "${spec_commit_map[$pkg_name]}" ] && continue
				[ -n "${commit_id}" ] && [ "${commit_id}" != "null" ] || continue
				spec_commit_map[$pkg_name]="${commit_id}"	# 时间倒序，保留第一个非 null
				pending=$(( pending - 1 ))
			done < <(ccb select snapshots _id=${snapshot_id} -f spec_commits 2>/dev/null \
				| jq -r '.[0]._source.spec_commits // {} | to_entries[] | "\(.key)\t\(.value.commit_id)"')
		done
		for pkg in ${pkglist[@]}
		do
			pkg=${pkg%%:*}
			grep -qxF "${pkg}" pkglist || continue
			commit_id="${spec_commit_map[$pkg]:-}"
			sed -i "/^${pkg//./\\.}:/d" ${commit_file_name}
			echo "${pkg}:${commit_id}" >> ${commit_file_name}
		done
		rm -f pkglist
	fi
	scp -i ${ssh_key} ${ssh_str} ${commit_file_name} root@${source_ip}:${commit_file_path} || return 1
	rm -f ${commit_file_name}
}

# download 64k rpms (kernel/umdk) for openEuler LTS SPx everything projects
function handle_64k_rpms() {
	local sp4_64k_projects=(
		"openEuler-24.03-LTS-SP4:everything"
	)
	if [[ ! " ${sp4_64k_projects[@]} " =~ " ${project} " ]]; then
		return 0
	fi

	local has_kernel=0 has_umdk=0
	for pkg in ${pkglist[@]}
	do
		case "${pkg%%:*}" in
			kernel) has_kernel=1 ;;
			umdk)   has_umdk=1 ;;
		esac
	done
	if [[ ${has_kernel} -eq 0 ]] && [[ ${has_umdk} -eq 0 ]]; then
		return 0
	fi

	local base_project=${project%%:everything*}
	local sp4_64k_url="https://dailybuild.openeuler.openatom.cn/EulerMaker/${base_project}/kernel-64k/Packages/"
	local sp4_64k_dir="kernel-64k-rpms"
	local rpm_patterns=()

	if [[ ${has_kernel} -eq 1 ]]; then
		rpm_patterns+=(
			"kernel-64k-[0-9]"
			"kernel-64k-devel-[0-9]"
			"kernel-64k-extra-modules-[0-9]"
			"kernel-64k-source-[0-9]"
		)
	fi
	if [[ ${has_umdk} -eq 1 ]]; then
		rpm_patterns+=("umdk-ums-64kb-[0-9]")
	fi

	rm -rf ${sp4_64k_dir} && mkdir -p ${sp4_64k_dir}

	# fetch directory listing and find actual rpm filenames
	wget -q -O ${sp4_64k_dir}/index.html ${sp4_64k_url} 2>/dev/null || {
		echo "[WARNING]: failed to access 64k url: ${sp4_64k_url}"
		rm -rf ${sp4_64k_dir}
		return 0
	}

	local downloaded=0
	for pattern in "${rpm_patterns[@]}"
	do
		rpm_file=$(grep -oP "${pattern}[^\"]*\.aarch64\.rpm" ${sp4_64k_dir}/index.html | head -1)
		if [[ -n "${rpm_file}" ]]; then
			wget -q -P ${sp4_64k_dir} "${sp4_64k_url}${rpm_file}" && downloaded=1
			echo "[INFO]: download 64k rpm: ${rpm_file}"
		else
			echo "[WARNING]: not found 64k rpm matching: ${pattern}"
		fi
	done

	if [[ ${downloaded} -eq 0 ]]; then
		echo "[WARNING]: no 64k rpms downloaded"
		rm -rf ${sp4_64k_dir}
		return 0
	fi

	# copy to update directory
	local arch_dir="${update_path}/aarch64/Packages"
	for rpm_file in ${sp4_64k_dir}/*.rpm
	do
		if [ -f "${rpm_file}" ]; then
			scp -i ${ssh_key} ${ssh_str} ${rpm_file} root@${source_ip}:${arch_dir}/ || return 1
		fi
	done

	# append rpm filenames to corresponding pkg rpmlist files
	for pkg in ${pkglist[@]}
	do
		local base_pkg=${pkg%%:*}
		case "${base_pkg}" in
			kernel)
				(cd ${sp4_64k_dir} && ls kernel-64k-*.rpm) 2>/dev/null >> ${project}-aarch64-${pkg}_rpmlist
				;;
			umdk)
				(cd ${sp4_64k_dir} && ls umdk-*.rpm) 2>/dev/null >> ${project}-aarch64-${pkg}_rpmlist
				;;
		esac
	done

	rm -rf ${sp4_64k_dir}
}

# csv_del_pkg <基础包名>：删掉 csv 中该基础包的所有行
# 用 awk 按首字段的“冒号前部分”精确比较，同时清掉历史遗留的“包名:子包名”键，避免叠加成多行
function csv_del_pkg() {
	local key=$1 tmp="${csv_file_name}.tmp"
	awk -F',' -v k="${key}" '{ b=$1; sub(/:.*/, "", b); if (b != k) print }' \
		"${csv_file_name}" > "${tmp}" && mv -f "${tmp}" "${csv_file_name}"
}

# save pkg rpm info file
function save_csv_file() {
	local suffix="$1"
	local csv_file_name="${2}${suffix:+_$suffix}.csv"
	local csv_file_path="${3}/${csv_file_name}"
	local base_pkg rpms line pkg_name

	local cmd="if [ ! -f ${csv_file_path} ];then touch ${csv_file_path};fi"
	ssh_cmd ${source_ip} "${cmd}"
	rm -f ${csv_file_name}
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${csv_file_path} ${work_path} || return 1
	# 远端文件可能带 CR，先统一行尾，否则删旧行会匹配不到
	sed -i 's/\r$//' ${csv_file_name} 2>/dev/null

	if [[ ${action} == "update" ]] || [[ ${action} == "create" ]];then
		declare -A pkg_rpms_map
		for pkg in ${pkglist[@]}
		do
			# 兜底归一：全角冒号/CR 会让整串被当成包名写进 csv（看起来像乱码）
			pkg=${pkg//：/:}
			pkg=${pkg%$'\r'}
			base_pkg=${pkg%%:*}
			[ -n "${base_pkg}" ] || continue
			rpms=$(cat ${project}-aarch64-${pkg}_rpmlist ${project}-x86_64-${pkg}_rpmlist 2>/dev/null | tr -d '\r')
			# 兼容只按基础包名落 rpmlist 的情况（ccb 返回目录名与传入名不一致时）
			if [ -z "${rpms}" ] && [ "${pkg}" != "${base_pkg}" ];then
				rpms=$(cat ${project}-aarch64-${base_pkg}_rpmlist ${project}-x86_64-${base_pkg}_rpmlist 2>/dev/null | tr -d '\r')
			fi
			pkg_rpms_map[$base_pkg]="${pkg_rpms_map[$base_pkg]:-} ${rpms}"
		done
		for base_pkg in ${!pkg_rpms_map[@]}
		do
			csv_del_pkg "${base_pkg}"
			# 同一基础包的多个子包合并成一行：去空行、去重、按 rpm 名排序
			rpms=$(echo ${pkg_rpms_map[$base_pkg]} | tr ' ' '\n' | sed '/^$/d' | sort -u | tr '\n' ' ')
			line="${base_pkg},${rpms% }"
			echo "${line}" >> ${csv_file_name}
		done
		unset pkg_rpms_map
	else
		for pkg in ${pkglist[@]}
		do
			pkg=${pkg//：/:}
			pkg=${pkg%$'\r'}
			pkg_name=${pkg%%:*}
			[ -n "${pkg_name}" ] || continue
			csv_del_pkg "${pkg_name}"
		done
	fi
	scp -i ${ssh_key} ${ssh_str} ${csv_file_name} root@${source_ip}:${csv_file_path} || return 1
	rm -f ${csv_file_name}
}

# Remove published rpms in update_xxx
function remove_published_rpm(){
	echo "[INFO]: Start delete published rpm from ${update_path}"
	declare -A published_src=() published_bin=()
	local path ar pkg pkg_rpm name pkg_rpmlist
	for path in ${publish_src_path[@]}
	do
		while read -r name
		do
			[ -n "${name}" ] && published_src[${name}]=1
		done <<< "$(ssh_cmd ${release_ip} "if [ -d ${path} ];then cd ${path} && { ls *.src.rpm 2>/dev/null || true; }; fi")"
	done

	for ar in aarch64 x86_64
	do
		for path in ${publish_bin_path[@]}
		do
			while read -r name
			do
				[ -n "${name}" ] && published_bin[${name}]=1
			done <<< "$(ssh_cmd ${release_ip} "if [ -d ${path}/${ar}/Packages ];then cd ${path}/${ar}/Packages && { ls *.rpm 2>/dev/null || true; }; fi")"
		done
	done

	rm -f pkglist
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${pkglist_file_path} ${work_path} || return 1

	local -a del_src=() del_bin=() del_pkgs=()
	local -A seen_src=()	# src.rpm 同时出现在两个架构的 _rpmlist 里，用它只提示一次
	for ar in aarch64 x86_64
	do
		for pkg in ${pkglist[@]}
		do
			pkg_rpmlist=$(cat ${project}-${ar}-${pkg}_rpmlist 2>/dev/null)
			[ -n "${pkg_rpmlist}" ] || continue
			for pkg_rpm in ${pkg_rpmlist[@]}
			do
				if [ -n "${published_src[${pkg_rpm}]}" ];then
					# src.rpm 只删一次
					if [ -z "${seen_src[${pkg_rpm}]}" ];then
						echo "[WARNING]: ${pkg_rpm} has been published, will delete from dailybuild ${update_path}/source"
						seen_src[${pkg_rpm}]=1
						del_src+=("${pkg_rpm}")
					fi
					del_pkgs+=("${pkg%%:*}")
				fi
				if [ -n "${published_bin[${pkg_rpm}]}" ];then
					echo "[WARNING]: ${pkg_rpm} has been published, will delete from dailybuild ${update_path}/${ar}"
					del_bin+=("${pkg_rpm}")
					del_pkgs+=("${pkg%%:*}")
				fi
			done
		done
	done

	# 校验待删 rpm 名的字符
	for name in ${del_src[@]} ${del_bin[@]}
	do
		case "${name}" in *[!A-Za-z0-9._+~%^-]*) echo "error: rpm 名含非法字符: ${name}"; return 1 ;; esac
	done
	# 合并远端命令
	local del_src_str="${del_src[*]}" del_bin_str="${del_bin[*]}"
	echo "[INFO] 待删除已发布包: src=[${del_src_str}] bin=[${del_bin_str}]"
	local -a rm_paths=()
	if [ -n "${del_src_str}" ];then
		for name in ${del_src_str}
		do
			rm_paths+=("${update_path}/source/Packages/${name}")
		done
		ssh_cmd ${source_ip} "rm -f ${rm_paths[*]}"
		rm_paths=()
	fi
	if [ -n "${del_bin_str}" ];then
		for ar in aarch64 x86_64
		do
			for name in ${del_bin_str}
			do
				rm_paths+=("${update_path}/${ar}/Packages/${name}")
			done
			ssh_cmd ${source_ip} "rm -f ${rm_paths[*]}"
			rm_paths=()
		done
	fi
	if [ ${#del_pkgs[@]} -gt 0 ];then
		for pkg in ${del_pkgs[@]}
		do
			sed -i "/^${pkg//./\\.}\$/d" pkglist
		done
	fi
	scp -i ${ssh_key} ${ssh_str} pkglist root@${source_ip}:${pkglist_file_path} || return 1
	rm -f pkglist
	echo "[INFO]: Finish delete published rpm from ${update_path}"
}

# Process the data
function parse_data(){
	local compare_file=$1
	local base_file=$2
	local pkg_path=$3
	[ -s ${base_file} ] || return 0
	if [[ ${action} == "del_pkg_rpm" ]];then
		comm -12 <(sort -u ${compare_file}) <(sort -u ${base_file}) | sed "s|^|${pkg_path}目录中多余二进制:|" >> check_result
	else
		comm -23 <(sort -u ${compare_file}) <(sort -u ${base_file}) | sed "s|^|${pkg_path}目录中缺少二进制:|" >> check_result
	fi
}

# Check packages binaries
function check_update_rpm() {
	local cmd msg pkg_arm_path pkg_src_path pkg_x86_path
	echo "Start checking update directory package binaries..."
	rm -f arm_rpmlist x86_rpmlist src_rpmlist check_result
	if [[ ${action} == "del_pkg_rpm" ]];then
		for pkg in ${pkglist[@]}
		do
			ccb ls -p ${project} ${pkg} -a aarch64 | grep "\.rpm" | sed 's/"//g;s/,//g;s/ //g' >> arm_rpmlist
			ccb ls -p ${project} ${pkg} -a x86_64 | grep "\.rpm" | sed 's/"//g;s/,//g;s/ //g' >> x86_rpmlist
		done
	else
		for pkg in ${pkglist[@]}
		do
			cat ${project}-aarch64-${pkg}_rpmlist >> arm_rpmlist
			cat ${project}-x86_64-${pkg}_rpmlist >> x86_rpmlist
		done
	fi
	cat arm_rpmlist x86_rpmlist | grep "\.src.rpm" | sort | uniq >> src_rpmlist
	sed -i '/.src.rpm/d' arm_rpmlist x86_rpmlist
	sed -i 's/^ *//g' arm_rpmlist src_rpmlist x86_rpmlist
	pkg_arm_path="${update_path}/aarch64/Packages"
	pkg_src_path="${update_path}/source/Packages"
	pkg_x86_path="${update_path}/x86_64/Packages"
	# 目录可能不存在或为空
	local tag=${update_path#/}
	tag=${tag//\//_}
	local arm_list="update_${tag}_arm_rpmlist" src_list="update_${tag}_src_rpmlist" x86_list="update_${tag}_x86_rpmlist"
	ssh_cmd ${source_ip} "rm -f /tmp/${arm_list} /tmp/${src_list} /tmp/${x86_list}" y >/dev/null 2>&1
	cmd="if [ -d ${pkg_arm_path} ];then cd ${pkg_arm_path} && { ls *.rpm 2>/dev/null || true; }; fi > /tmp/${arm_list}; if [ -d ${pkg_src_path} ];then cd ${pkg_src_path} && { ls *.rpm 2>/dev/null || true; }; fi > /tmp/${src_list}; if [ -d ${pkg_x86_path} ];then cd ${pkg_x86_path} && { ls *.rpm 2>/dev/null || true; }; fi > /tmp/${x86_list}; true"
	ssh_cmd ${source_ip} "${cmd}"
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:/tmp/${arm_list} ${work_path} || return 1
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:/tmp/${src_list} ${work_path} || return 1
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:/tmp/${x86_list} ${work_path} || return 1
	cmd="cd /tmp && rm -f ${arm_list} ${src_list} ${x86_list}"
	ssh_cmd ${source_ip} "${cmd}"

	parse_data arm_rpmlist ${arm_list} ${pkg_arm_path}
	parse_data src_rpmlist ${src_list} ${pkg_src_path}
	parse_data x86_rpmlist ${x86_list} ${pkg_x86_path}
	if [[ ${action} != "del_pkg_rpm" ]] && [ ! -s arm_rpmlist ] && [ ! -s x86_rpmlist ];then
		echo "[ERROR] 两个架构都没有下载到任何 rpm，请检查上面的 ccb 下载输出。"
		rm -f arm_rpmlist src_rpmlist x86_rpmlist ${arm_list} ${src_list} ${x86_list} check_result
		exit 1
	fi
	echo "======================检查结果汇总======================"
	if [ -s check_result ];then
		if [[ ${action} == "del_pkg_rpm" ]];then
			echo "删除${update_path}目录中软件包(${pkglist[@]})的二进制失败!"
		else
			cat check_result
		fi
		rm -f arm_rpmlist src_rpmlist x86_rpmlist ${arm_list} ${src_list} ${x86_list} check_result
		exit 1
	fi
	[[ ${action} == "del_pkg_rpm" ]] && echo "删除${update_path}目录中软件包(${pkglist[@]})的二进制成功!"
	echo "经过检查后，${update_path}目录中软件包(${pkglist[@]})的二进制无缺失且无多余！"
	rm -f arm_rpmlist src_rpmlist x86_rpmlist ${arm_list} ${src_list} ${x86_list} check_result
}

# 下载并上传单个 (软件包, 架构) 的 rpm
function copy_one_pkg() {
	local pkg=$1
	local ar=$2
	local rpm_dir="${project}-${ar}-${pkg}"
	local i rc src base
	for i in {1..5}
	do
		ccb download os_project=${project} packages=${pkg} architecture=${ar} -b all -s -d 2>/dev/null
		rc=$?
		if [ ${rc} -eq 0 ];then
			break
		fi
		if [ ${i} -eq 5 ];then
			echo "error: ccb download package:${pkg} arch:${ar} failed."
			return 1
		fi
		echo "error: ccb download package:${pkg} arch:${ar} failed, will try again after backoff."
		sleep $(( i * 2 ))	# 退避
	done

	if compgen -G "./${rpm_dir}/*.rpm" >/dev/null;then
		ls ./${rpm_dir}/*.rpm | awk -F'/' '{print $NF}' > ${rpm_dir}_rpmlist
	else
		echo "[WARNING]: ${pkg} (${ar}) 没有下到任何 rpm，请确认该分支是否存在该软件包。" >&2
		: > ${rpm_dir}_rpmlist
	fi

	# src.rpm 只上传一次
	for src in ./${rpm_dir}/*.src.rpm
	do
		[ -e "${src}" ] || continue
		base=$(basename "${src}")
		if [ -d ".src_uploaded/${base}" ];then
			rm -f "${src}"
			continue
		fi
		mkdir -p .src_uploaded 2>/dev/null
		if mkdir ".src_uploaded/${base}" 2>/dev/null;then
			if ! scp -i ${ssh_key} ${ssh_str} "${src}" root@${source_ip}:${update_path}/source/Packages/;then
				rmdir ".src_uploaded/${base}" 2>/dev/null	# 上传失败：放开标记，让另一个架构的任务补传
				echo "error: upload ${base} failed."
				return 1
			fi
		fi
		rm -f "${src}"
	done

	if compgen -G "./${rpm_dir}/*.rpm" >/dev/null;then
		if ! scp -i ${ssh_key} ${ssh_str} ./${rpm_dir}/*.rpm root@${source_ip}:${update_path}/${ar}/Packages/;then
			echo "error: upload ${pkg} (${ar}) rpms failed."
			return 1	# 保留 ${rpm_dir}，便于排查
		fi
	fi
	rm -rf ${rpm_dir}
	return 0
}

# Create UPDATE directory and add package binaries
function copy_rpm() {
	local cmd="if [ ! -d ${update_path} ];then mkdir -p ${update_path} && cd ${update_path} && mkdir -p aarch64/Packages x86_64/Packages source/Packages;fi; touch ${update_path}/pkglist"
	ssh_cmd ${source_ip} "${cmd}"
	log_ts "[INFO] ${source_ip}:${update_path} 并发下载 ${COPY_JOBS} 路"
	rm -rf .src_uploaded	# 上次运行中途失败留下的标记会让 src.rpm 被误判成已上传
	rm -f pkglist
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${pkglist_file_path} ${work_path} || return 1
	local pkg ar pid n_fail=0
	local -a pids=()
	for pkg in ${pkglist[@]}
	do
		for ar in aarch64 x86_64
		do
			while [ ${#pids[@]} -ge ${COPY_JOBS} ]
			do
				wait "${pids[0]}" || n_fail=$(( n_fail + 1 ))
				pids=("${pids[@]:1}")
			done
			copy_one_pkg "${pkg}" "${ar}" &
			pids+=($!)
		done
	done
	for pid in "${pids[@]}"
	do
		wait "${pid}" || n_fail=$(( n_fail + 1 ))
	done
	rm -rf .src_uploaded
	if [ ${n_fail} -ne 0 ];then
		echo "error: ${n_fail} 个 (软件包,架构) 下载或上传失败，请检查上面的 error 输出。"
		return 1
	fi
	for pkg in ${pkglist[@]}
	do
		echo ${pkg%%:*} >> pkglist
	done
	sort -u pkglist -o pkglist
	scp -i ${ssh_key} ${ssh_str} pkglist root@${source_ip}:${pkglist_file_path} || return 1
	rm -f pkglist
}

# Delete UPDATE directory
function del_update_dir(){
	local cmd="if [ -d ${update_path} ];then rm -rf ${update_path} && echo \"删除${update_path}目录成功.\";fi"
	ssh_cmd ${source_ip} "${cmd}"
}

# Update packages binaries
function update_rpm(){
	local cmd="if [ ! -d ${update_path} ];then echo \"error: ${update_path} is not exist，请先用 action=create 对同一 update_dir 建目录.\" && exit 1;fi"
	ssh_cmd ${source_ip} "${cmd}"
	echo "开始更新${update_path}目录中软件包(${pkglist[@]})的二进制!"
	must_step del_pkg_rpm
	must_step copy_rpm
}

# 把 rpm 名列表拼成 find 的 -name 表达式
function build_find_expr() {
	local name expr=""
	for name in "$@"
	do
		case "${name}" in *[!A-Za-z0-9._+~%^-]*) echo "error: rpm 名含非法字符: ${name}" >&2; return 1 ;; esac
		expr="${expr} -o -name ${name}"
	done
	echo "${expr# -o }"
}

# Delete packages binaries
function del_pkg_rpm() {
	rm -f ${csv_file_name}
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${csv_file_path} ${work_path} || return 1
	local pkg pkg_name name expr rpms cmd
	for pkg in ${pkglist[@]}
	do
		pkg_name=${pkg%%:*}
		rpms=$(grep "^${pkg_name}," ${csv_file_name} | awk -F',' '{print $NF}')
		[ -n "${rpms}" ] || continue
		# 每个包拼一条 find 表达式
		expr=$(build_find_expr ${rpms[@]}) || return 1
		cmd="cd ${update_path} && find . \\( ${expr} \\) -delete"
		ssh_cmd ${source_ip} "${cmd}"
	done
	if [[ ${action} == "del_pkg_rpm" ]];then
		rm -f pkglist
		scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${pkglist_file_path} ${work_path} || return 1
		for pkg in ${pkglist[@]}
		do
			pkg_name=${pkg%%:*}
			sed -i "/^${pkg_name//./\\.}\$/d" pkglist
		done
		scp -i ${ssh_key} ${ssh_str} pkglist root@${source_ip}:${pkglist_file_path} || return 1
		rm -f pkglist
	fi
}
# 备份一个架构的 rpm 到 backup_path
# 返回 0 备份成功；1 备份失败；2 该架构没有 rpm
function backup_arch() {
	local arch=$1 n
	n=$(ssh_cmd ${source_ip} "ls ${update_path}/${arch}/Packages/*.rpm 2>/dev/null | wc -l")
	[ "${n:-0}" -gt 0 ] || return 2
	ssh_cmd ${source_ip} "cp -lrf ${update_path}/${arch}/Packages/*.rpm ${backup_path}/${arch}/Packages/" || return 1
}

function relay_arch(){
	local arch=$1
	shift
	local -a files=("$@")
	local f
	rm -rf "${arch}" && mkdir -p "${arch}"
	echo "[INFO] ${arch}: 开始 pull+push"
	if [ ${#files[@]} -eq 0 ];then
		if ! scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${update_path}/${arch}/Packages/*.rpm ./${arch}/;then
			echo "error: relay pull ${arch} failed."
			return 1
		fi
	else
		for f in "${files[@]}"
		do
			if ! scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${update_path}/${arch}/Packages/${f} ./${arch}/;then
				echo "error: relay pull ${arch} failed."
				return 1
			fi
		done
	fi
	if ! scp -i ${ssh_key} ${ssh_str} ./${arch}/*.rpm root@${release_ip}:${release_path}/${arch}/Packages/;then
		echo "error: relay push ${arch} failed."
		return 1
	fi
	echo "[INFO] ${arch}: scp 同步成功"
}

# 发布一个架构：源端备份后同步到发布端，直拉失败回退 scp 中转
# 参数：arch [rpm 文件名...]；不传文件名表示该架构全部 rpm
# 返回：0 成功；1 失败；2 该架构没有 rpm（仅全量模式）
function release_arch(){
	local arch=$1
	shift
	local -a files=("$@")
	local -a srcs=()
	local f
	if [ ${#files[@]} -eq 0 ];then
		local backup_rc
		backup_arch "${arch}"
		backup_rc=$?
		[ ${backup_rc} -eq 2 ] && return 2
		if [ ${backup_rc} -ne 0 ];then
			echo "error: ${arch}: 备份 ${update_path}/${arch}/Packages 到 ${backup_path}/${arch}/Packages 失败"
			return 1
		fi
		srcs=("${update_path}/${arch}/Packages/")
	else
		for f in "${files[@]}"
		do
			srcs+=("${update_path}/${arch}/Packages/${f}")
		done
		ssh_cmd ${source_ip} "cp -lrf ${srcs[*]} ${backup_path}/${arch}/Packages/" || return 1
	fi
	if [ "${USE_PULL}" = "1" ];then
		local -a remote=()
		for f in "${srcs[@]}"
		do
			remote+=("root@${source_ip}:${f}")
		done
		if ssh_release ${release_ip} "timeout ${SCP_TIMEOUT} rsync -av --partial -e 'ssh ${RSYNC_SSH_OPT}' ${remote[*]} ${release_path}/${arch}/Packages/";then
			echo "[INFO] ${arch}: rsync 同步成功"
			return 0
		fi
		echo "[WARN] ${arch}: 发布端直拉失败，改用 scp 中转"
		USE_PULL=0
	fi
	relay_arch ${arch} "${files[@]}"
}

function ssh_release(){
	local ip=$1; shift
	local aopt=""
	[ -n "${SSH_AUTH_SOCK}" ] && aopt="-A"
	ssh ${aopt} -i ${ssh_key} ${ssh_str} root@${ip} "$*"
}

# 发布端经 ssh-agent 拉取源端 rpm
AGENT_OWNED_PID=""
function cleanup_agent(){
	[ -n "${AGENT_OWNED_PID}" ] && kill "${AGENT_OWNED_PID}" 2>/dev/null
	AGENT_OWNED_PID=""
}
function ensure_agent(){
	if [ -n "${SSH_AUTH_SOCK}" ] && ssh-add -l >/dev/null 2>&1;then
		return 0
	fi
	command -v ssh-agent >/dev/null 2>&1 || return 1
	unset SSH_AUTH_SOCK SSH_AGENT_PID
	eval "$(ssh-agent -s)" >/dev/null 2>&1 || return 1
	AGENT_OWNED_PID="${SSH_AGENT_PID}"
	ssh-add "${ssh_key}" </dev/null >/dev/null 2>&1 || { cleanup_agent; return 1; }
	return 0
}
# 同一 branch 同一时间只允许一个任务操作（不同 update_dir 也会串行）
# 抢锁结果：ok / busy / 其他（ssh 失败）
function try_lock(){
	ssh_cmd ${source_ip} "if mkdir ${LOCK_DIR} 2>/dev/null;then echo \"\$(hostname):\$\$:\$(date +%s)\" > ${LOCK_DIR}/owner; echo ok;else echo busy;fi" y
}
# 读锁状态：fresh:owner / stale:owner（超过 TTL）/ noowner:owner（锁目录在但没有有效 owner）
function lock_status(){
	ssh_cmd ${source_ip} "o=\$(cat ${LOCK_DIR}/owner 2>/dev/null); ts=\${o##*:}; case \"\${ts}\" in ''|*[!0-9]*) echo \"noowner:\${o}\" ;; *) if [ \$(( (\$(date +%s) - ts) / 60 )) -ge ${LOCK_TTL_MIN} ];then echo \"stale:\${o}\";else echo \"fresh:\${o}\";fi ;; esac" y
}
function lock_branch(){
	LOCK_DIR="${branch_path}/.lock"
	local out owner
	out=$(try_lock)
	if [ "${out}" = "ok" ];then
		LOCK_PATH="${LOCK_DIR}"
		echo "[INFO] 已锁定 ${branch}"
		return 0
	fi
	[ "${out}" = "busy" ] || { echo "error: 连接源端 ${source_ip} 失败，无法加锁"; return 1; }
	out=$(lock_status)
	# 抢锁与写 owner 之间有极短窗口：owner 缺失先等一下再看，仍缺失才按残留锁处理
	if [ "${out}" != "${out#noowner:}" ];then
		sleep 2
		out=$(lock_status)
	fi
	case "${out}" in
		stale:*|noowner:*)
			owner="${out#*:}"
			if [ "${out}" = "${out#noowner:}" ];then
				echo "[WARN] 清理残留锁 ${LOCK_DIR}（owner=${owner}，持有超过 ${LOCK_TTL_MIN} 分钟）"
			else
				echo "[WARN] 清理残留锁 ${LOCK_DIR}（owner 缺失，持锁进程可能被强杀）"
			fi
			ssh_cmd ${source_ip} "rm -rf ${LOCK_DIR}" y >/dev/null 2>&1
			out=$(try_lock)
			[ "${out}" = "ok" ] && { LOCK_PATH="${LOCK_DIR}"; echo "[INFO] 已锁定 ${branch}"; return 0; }
			echo "error: ${branch} 的锁刚被别人抢走，请稍后重试。"
			return 1
			;;
		fresh:*)
			owner="${out#fresh:}"
			echo "error: ${branch} 正在被 ${owner} 操作，请稍后重试；确认无人在跑可设 FORCE_UNLOCK=1 清锁。"
			return 1
			;;
		*)
			echo "error: 读取 ${LOCK_DIR} 状态失败（源端 ${source_ip}），请检查网络后重试。"
			return 1
			;;
	esac
}

function unlock_branch(){
	[ -n "${LOCK_PATH}" ] || return 0
	ssh_cmd ${source_ip} "rm -rf ${LOCK_PATH}" >/dev/null 2>&1
}

trap 'cleanup_agent; unlock_branch; prof_summary' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Publish all packages binaries
function release_rpm(){
	local cmd="if [ ! -d ${update_path} ];then echo \"error: ${update_path} is not exist，请先确认该 update_dir 已经 create 成功.\" && exit 1;fi"
	ssh_cmd ${source_ip} "${cmd}"

	cmd="if [ ! -d ${backup_path} ];then mkdir -p ${backup_path}/aarch64/Packages ${backup_path}/x86_64/Packages ${backup_path}/source/Packages;fi"
	ssh_cmd ${source_ip} "${cmd}"

	cmd="if [ ! -d ${release_path} ];then mkdir -p ${release_path}/aarch64/Packages ${release_path}/x86_64/Packages ${release_path}/source/Packages;fi"
	ssh_cmd ${release_ip} "${cmd}"

	local arch rc released=0
	USE_PULL=0
	ensure_agent && USE_PULL=1
	if [ -z "${pkglist[*]}" ];then
		echo "start release ${update_path} directory all rpms file."
		for arch in ${arch_list[@]}
		do
			release_arch ${arch}
			rc=$?
			if [ ${rc} -eq 2 ];then
				echo "[INFO] ${arch} 目录下没有 rpm，跳过"
				continue
			fi
			[ ${rc} -eq 0 ] || return 1
			released=$(( released + 1 ))
		done
		if [ ${released} -eq 0 ];then
			echo "[WARNING] ${update_path} 目录里没有任何 rpm，跳过"
		else
			echo "release all rpms succeed."
		fi
		return 0
	fi

	# 指定包发布
	local expr="" res pkg name
	local -a all_names=() found=() names=()
	rm -f ${csv_file_name} pkglist
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${pkglist_file_path} ${work_path} || return 1
	scp -i ${ssh_key} ${ssh_str} root@${source_ip}:${csv_file_path} ${work_path} || return 1
	for pkg in ${pkglist[@]}
	do
		# csv 与远端 pkglist 都按基础包名记录，带子包后缀的入参要按基础包名查
		name=${pkg%%:*}
		if ! grep -qxF "${name}" pkglist;then
			echo "warning: not find package:${pkg} in ${update_path} directory."
			continue
		fi
		for name in $(grep "^${pkg%%:*}," ${csv_file_name} | awk -F',' '{print $NF}')
		do
			all_names+=("${name}")
		done
	done
	expr=$(build_find_expr ${all_names[@]}) || return 1
	if [ -n "${expr}" ];then
		while read -r res
		do
			[ -n "${res}" ] && found+=("${res}")
		done <<< "$(ssh_cmd ${source_ip} "find ${update_path} -maxdepth 3 \\( ${expr} \\) -print")"
	fi
	local n_exp n_found
	n_exp=$(printf '%s\n' "${all_names[@]}" | sed '/^$/d' | sort -u | wc -l)
	n_found=$(printf '%s\n' "${found[@]}" | awk -F'/' 'NF{print $NF}' | sort -u | wc -l)
	if [ "${n_found:-0}" -lt "${n_exp:-0}" ];then
		echo "warning: 期望发布 ${n_exp} 个 rpm，实际在 ${update_path} 找到 ${n_found} 个，缺失的不会发布。"
	fi
	rm -f ${csv_file_name}
	if [ ${#found[@]} -eq 0 ];then
		echo "warning: nothing to release."
		exit 1
	fi
	echo "start release ${update_path} directory package:${pkglist[@]}"
	for arch in ${arch_list[@]}
	do
		names=()
		for res in "${found[@]}"
		do
			case "${res}" in */${arch}/Packages/*) names+=("${res##*/}") ;; esac
		done
		[ ${#names[@]} -eq 0 ] && continue
		release_arch ${arch} "${names[@]}" || return 1
	done
	rm -rf ${arch_list[@]}
	echo "release some packages rpms succeed."
}


# Main
function main() {
	if [ $# -lt 6 ] || [ $# -gt 7 ];then
		echo "Error: please check the params."
		usage
		exit 1
	fi
	action=$1
	project=$2
	update_dir=$3
	source_ip=$4
	release_ip=$5
	ssh_key=$6
	pkglist=$7

	if [ "x${update_dir}" == "x" ];then
		update_dir="update_"`date +%Y%m%d`
	fi
	# update_dir 仅允许安全字符
	case "${update_dir}" in
		""|.|..|*[!A-Za-z0-9._-]*)	echo "error: update_dir=\"${update_dir}\" 不合法（只允许字母数字与 . _ -，且不能是 . 或 ..）"; exit 1 ;;
	esac

	if [ -z "${action}" ] || [ -z "${project}" ] || [ -z "${update_dir}" ] || [ -z "${source_ip}" ] || [ -z "${release_ip}" ] || [ -z "${ssh_key}" ];then
		echo "Error: please check the params."
		usage
		exit 1
	fi

	case "${action}" in
		create|del_pkg_rpm|update)
			if [ -z "${pkglist}" ];then
				echo "Error: pkglist is empty."
				usage
				exit 1
			fi ;;
	esac

	if [[ ${project} =~ "everything" ]];then
		tmp_str=${project%%:everything*}
		branch=${tmp_str%%-everything*}
		branch=${branch##*:}	# 兼容 64kb:openEuler-xxx:everything 这类带工程前缀的写法
		# 64kb 工程沿用历史独立仓库：openEuler-22.03-LTS-64kb（去掉 SPx 后加 -64kb）
		if [ "${project%%:*}" = "64kb" ];then
			branch="${branch%-SP*}-64kb"
		fi
		branch_path="/repo/openeuler/repo.openeuler.org/${branch}"
		update_path="${branch_path}/${update_dir}"
		backup_path="${branch_path}/update"
		release_path="/repo/openeuler/${branch}/update"
		publish_src_path=(/repo/openeuler/${branch}/source/Packages /repo/openeuler/${branch}/update/source/Packages)
		publish_bin_path=(/repo/openeuler/${branch}/everything /repo/openeuler/${branch}/debuginfo /repo/openeuler/${branch}/update)
	elif [[ ${project} =~ "epol" ]];then
		tmp_str=${project%%:epol*}
		branch=${tmp_str%%-epol*}
		branch_path="/repo/openeuler/repo.openeuler.org/${branch}/EPOL"
		update_path="${branch_path}/${update_dir}/main"
		backup_path="${branch_path}/update/main"
		release_path="/repo/openeuler/${branch}/EPOL/update/main"
		publish_src_path=(/repo/openeuler/${branch}/EPOL/update/main/source/Packages /repo/openeuler/${branch}/EPOL/main/source/Packages)
		publish_bin_path=(/repo/openeuler/${branch}/EPOL/update/main /repo/openeuler/${branch}/EPOL/main)
	elif [[ ${project} =~ "Multi-Version" ]];then
		tmp_str=${project%%_Epol_*}
		branch=${tmp_str//_/-}
		tmp_str=${project##*Multi-Version_}
		pkg=${tmp_str%_*}
		ver=${tmp_str#*_}
		branch_path="/repo/openeuler/repo.openeuler.org/${branch}/EPOL"
		update_path="${branch_path}/${update_dir}/multi_version/${pkg}/${ver}"
		backup_path="${branch_path}/update/multi_version/${pkg}/${ver}"
		release_path="/repo/openeuler/${branch}/EPOL/update/multi_version/${pkg}/${ver}"
		publish_src_path=(/repo/openeuler/${branch}/EPOL/multi_version/${pkg}/${ver}/source/Packages /repo/openeuler/${branch}/EPOL/update/multi_version/${pkg}/${ver}/source/Packages)
		publish_bin_path=(/repo/openeuler/${branch}/EPOL/multi_version/${pkg}/${ver} /repo/openeuler/${branch}/EPOL/update/multi_version/${pkg}/${ver})
	else
		echo "error: the project name is not standard."
		exit 1
	fi

	work_path=${PWD}
	pkglist=${pkglist//,/ }
	# 包名归一：全角冒号按半角处理，去掉 CR 和多余空白，避免整串名字进 csv
	pkglist=${pkglist//：/:}
	pkglist=${pkglist//$'\r'/}
	arch_list=(aarch64 source x86_64)
	json_file_name="${branch}-update.json"
	json_file_path="${branch_path}/${json_file_name}"
	csv_file_name="${branch}.csv"
	csv_file_path="${update_path}/${csv_file_name}"
	commit_file_name="${branch}-package-commit.txt"
	commit_file_path="${update_path}/${commit_file_name}"
	pkglist_file_path="${update_path}/pkglist"
	ssh_str="-o BatchMode=yes -o ServerAliveInterval=60 -o ServerAliveCountMax=3 -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
	prof_init
	if [ "${FORCE_UNLOCK}" = "1" ];then
		LOCK_PATH="${branch_path}/.lock"
		unlock_branch
		echo "[INFO] 已强制解锁 ${branch}"
		exit 0
	fi
	# 默认不加锁（SKIP_LOCK=1）；Jenkins 并行构建时设 SKIP_LOCK=0
	[ "${SKIP_LOCK}" = "1" ] || lock_branch || exit 1

	install_jq
	install_createrepo >/dev/null	# 源端优先装 createrepo_c，装不上退回 createrepo
	command -v jq >/dev/null 2>&1 || { echo "error: 运行机缺少 jq，请先安装"; exit 1; }
	case "${action}" in
		create)
			must_step copy_rpm
			must_step handle_64k_rpms
			must_step update_json_file
			must_step save_csv_file "${action}" "${branch}" "${update_path}"
			must_step save_csv_file "" "${branch}" "${update_path}"
			must_step check_update_rpm
			must_step remove_published_rpm
			must_step update_repodata ${source_ip} ${update_path}
			must_step save_pkg_commits
			;;
		update)
			must_step update_rpm
			must_step handle_64k_rpms
			must_step save_csv_file "${action}" "${branch}" "${update_path}"
			must_step save_csv_file "" "${branch}" "${update_path}"
			must_step check_update_rpm
			must_step remove_published_rpm
			must_step update_repodata ${source_ip} ${update_path}
			must_step save_pkg_commits
			;;
		del_update_dir)
			must_step del_update_dir
			must_step update_json_file
			;;
		del_pkg_rpm)
			must_step del_pkg_rpm
			must_step check_update_rpm
			must_step save_csv_file "${action}" "${branch}" "${update_path}"
			must_step save_csv_file "" "${branch}" "${update_path}"
			must_step update_repodata ${source_ip} ${update_path}
			must_step save_pkg_commits
			;;
		release)
			must_step release_rpm
			must_step save_csv_file "${action}" "${branch}" "${update_path}"
			must_step update_repodata ${release_ip} ${release_path}
			must_step update_json_file
			;;
		*)
			echo "error, please check parameters"
			exit 1
			;;
	esac
}

main "$@"
