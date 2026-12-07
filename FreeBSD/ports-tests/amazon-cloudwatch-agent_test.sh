#!/bin/sh
# sysutils/amazon-cloudwatch-agent regression test: install the poudriere
# package, translate a JSON config with the FreeBSD paths the port patches
# in, validate it, gather real metrics once in -test mode, then drive the
# port's rc.d script (daemon(8) supervisor + start-amazon-cloudwatch-agent
# exec'ing the agent as cwagent) through start / crash respawn / stop.
#
# Needs no AWS account: nothing is sent to CloudWatch. Off EC2 the agent
# may log credential errors; the test only asserts it keeps running.
#
# Runs on the host as root (via sudo): the service writes into
# /usr/local/etc/amazon-cloudwatch-agent, /var/log/amazon-cloudwatch-agent
# and /var/run/amazon-cloudwatch-agent. Refuses to run when the agent is
# already configured or running there.
#
# Do not wrap in timeout(1): it is a process reaper, so the daemon(8)
# supervisor would reparent to it instead of init.
#
# Exit: 0 all PASS (SKIP allowed), 1 any FAIL, 2 setup failure.
set -u

PORT_NAME=amazon-cloudwatch-agent
RC_NAME=amazon-cloudwatch-agent
# daemon(8) -t title and rc.conf prefix: rc.d name= cannot hold dashes
RC_VAR=amazon_cloudwatch_agent
JAIL=${JAIL:-builder}
TREE=${TREE:-official}
PKGDIR=/usr/local/poudriere/data/packages/${JAIL}-${TREE}/.latest/All
SUDO=${SUDO:-sudo}
LIBEXEC=/usr/local/libexec/${PORT_NAME}
AGENT=${LIBEXEC}/amazon-cloudwatch-agent
ETCDIR=/usr/local/etc/${PORT_NAME}
LOGDIR=/var/log/${PORT_NAME}
RUNDIR=/var/run/${PORT_NAME}
SUP_PIDFILE=${RUNDIR}/daemon.pid
AGENT_PIDFILE=${RUNDIR}/amazon-cloudwatch-agent.pid
TDIR=$(mktemp -d /tmp/${PORT_NAME}-test.XXXXXX)
chmod 755 "${TDIR}"

pass=0 fail=0 skip=0
ok()   { pass=$((pass + 1)); echo "PASS  $*"; }
ko()   { fail=$((fail + 1)); echo "FAIL  $*"; }
sk()   { skip=$((skip + 1)); echo "SKIP  $*"; }
die()  { echo "EXIT: $*" >&2; exit 2; }
check() { # description command...
	_d=$1; shift
	if "$@" >/dev/null 2>&1; then ok "${_d}"; else ko "${_d}"; fi
}
wait_for() { # seconds command...
	_n=$1; shift
	while [ "${_n}" -gt 0 ]; do
		"$@" >/dev/null 2>&1 && return 0
		sleep 1; _n=$((_n - 1))
	done
	return 1
}
# Run a command with an in-script watchdog (not timeout(1), see header).
# Output goes to ${TDIR}/<label>.out; returns the command's exit status,
# or 124 when it had to be killed.
run_wd() { # label seconds command...
	_l=$1 _n=$2; shift 2
	"$@" > "${TDIR}/${_l}.out" 2>&1 &
	_j=$!
	while [ "${_n}" -gt 0 ] && kill -0 ${_j} 2>/dev/null; do
		sleep 1; _n=$((_n - 1))
	done
	if kill -0 ${_j} 2>/dev/null; then
		kill -9 ${_j} 2>/dev/null; wait ${_j} 2>/dev/null; return 124
	fi
	wait ${_j}
}
sup_pid()   { ${SUDO} cat ${SUP_PIDFILE} 2>/dev/null | tr -d '[:space:]'; }
# The agent proper runs with -config; "amazon-cloudwatch-agent
# config-translator" is a short-lived root child started just before it.
AGENT_RE="^${AGENT} -config "
agent_pid() { pgrep -f "${AGENT_RE}" | head -1; }
n_agent()   { pgrep -f "${AGENT_RE}" | wc -l | tr -d ' '; }
alive()     { [ -n "$1" ] && ${SUDO} kill -0 "$1" 2>/dev/null; }
agent_up()  { [ -n "$(agent_pid)" ]; }
agent_down() { [ "$(n_agent)" = 0 ]; }

GENERATED="amazon-cloudwatch-agent.json amazon-cloudwatch-agent.toml
	amazon-cloudwatch-agent.yaml env-config.json log-config.json"

cleanup() {
	# Not "service onestop": rc.subr waits forever on a hung agent.
	${SUDO} pkill -9 -f "daemon: ${RC_VAR}" 2>/dev/null || true
	${SUDO} pkill -9 -f "^${AGENT} " 2>/dev/null || true
	for _f in ${GENERATED}; do ${SUDO} rm -f "${ETCDIR}/${_f}"; done
	${SUDO} rm -rf "${ETCDIR}/backup-configs"
	${SUDO} sh -c "rm -rf ${LOGDIR}/* ${RUNDIR}/*" 2>/dev/null
	rm -rf "${TDIR}"
	[ -n "${PREINSTALLED}" ] || \
		${SUDO} pkg delete -y "${PORT_NAME}" >/dev/null 2>&1 || true
}

# --- guards ------------------------------------------------------------
pgrep -f "${PORT_NAME}" >/dev/null && die "an ${PORT_NAME} process is running"
for _f in ${GENERATED}; do
	[ -e "${ETCDIR}/${_f}" ] && die "${ETCDIR}/${_f} exists: refusing to touch a real install"
done
[ -n "$(ls -A ${ETCDIR}/amazon-cloudwatch-agent.d 2>/dev/null)" ] && \
	die "${ETCDIR}/amazon-cloudwatch-agent.d is not empty"

PKG=$(ls -t ${PKGDIR}/${PORT_NAME}-[0-9]*.pkg 2>/dev/null | head -1)
[ -n "${PKG}" ] || die "no ${PORT_NAME} package in ${PKGDIR}"
PREINSTALLED=$(pkg query %n-%v "${PORT_NAME}" 2>/dev/null || true)
trap cleanup EXIT
trap 'exit 2' INT TERM

${SUDO} pkg install -fy "${PKG}" >/dev/null || die "pkg install ${PKG}"
echo "INFO  testing ${PKG##*/}${PREINSTALLED:+ (was ${PREINSTALLED}, kept installed)}"

# --- 1. install layout and version -------------------------------------
check "user cwagent exists" pw usershow cwagent
check "wizard symlink in bin" test -x /usr/local/bin/amazon-cloudwatch-agent-config-wizard
check "common-config.toml installed from sample" test -f ${ETCDIR}/common-config.toml
want=$(pkg query %v ${PORT_NAME} | sed 's/[_,].*//')
got=$(${AGENT} -version 2>&1)
case "${got}" in
"CWAgent/${want} ("*"; freebsd; "*) ok "version ${want} (${got})" ;;
*) ko "version: want CWAgent/${want} (...; freebsd; ...), got '${got}'" ;;
esac

# --- 2. translate JSON -> TOML ------------------------------------------
cat > "${TDIR}/config.json" <<'EOF'
{
  "agent": {
    "metrics_collection_interval": 10,
    "region": "us-east-1",
    "run_as_user": "cwagent"
  },
  "metrics": {
    "namespace": "CWAgentFreeBSDTest",
    "metrics_collected": {
      "cpu": {"measurement": ["cpu_usage_idle", "cpu_usage_user"], "totalcpu": true},
      "mem": {"measurement": ["mem_used_percent"]},
      "disk": {"measurement": ["used_percent"], "resources": ["/"]},
      "swap": {"measurement": ["swap_used_percent"]},
      "net": {"measurement": ["bytes_sent", "bytes_recv"]},
      "netstat": {"measurement": ["tcp_established", "tcp_listen", "udp_socket"]}
    }
  },
  "logs": {
    "logs_collected": {
      "files": {
        "collect_list": [
          {"file_path": "/var/log/messages", "log_group_name": "cwa-freebsd-test"}
        ]
      }
    }
  }
}
EOF
TOML=${TDIR}/config.toml
run_wd translate 120 ${LIBEXEC}/config-translator --input "${TDIR}/config.json" \
	--output "${TOML}" --mode onPremise --config ${ETCDIR}/common-config.toml
rc=$?
if [ ${rc} -eq 0 ] && [ -s "${TOML}" ]; then
	ok "config-translator: TOML written"
else
	ko "config-translator: exit ${rc} ($(grep -v '^\s' ${TDIR}/translate.out | tail -2 | tr '\n' ' '))"
fi
for _s in cpu mem disk swap net netstat logfile; do
	check "TOML: [[inputs.${_s}]]" grep -q "^  \[\[inputs\.${_s}\]\]" "${TOML}"
done
check "TOML: agent log in ${LOGDIR}" \
	grep -q "logfile = \"${LOGDIR}/amazon-cloudwatch-agent.log\"" "${TOML}"
check "TOML: log state in ${LOGDIR}/state" \
	grep -q "file_state_folder = \"${LOGDIR}/state\"" "${TOML}"
check "TOML: no /opt/aws path" sh -c "! grep -q /opt/aws '${TOML}'"

# CollectD defaults point at net-mgmt/collectd5's files, not Linux paths.
printf '{"agent":{"region":"us-east-1"},"metrics":{"metrics_collected":{"collectd":{}}}}\n' \
	> "${TDIR}/collectd.json"
run_wd translate-collectd 120 ${LIBEXEC}/config-translator \
	--input "${TDIR}/collectd.json" --output "${TDIR}/collectd.toml" \
	--mode onPremise --config ${ETCDIR}/common-config.toml
check "TOML: collectd types.db in /usr/local/share/collectd" \
	grep -q '"/usr/local/share/collectd/types.db"' "${TDIR}/collectd.toml"
check "TOML: collectd auth_file in /usr/local/etc/collectd" \
	grep -q '"/usr/local/etc/collectd/auth_file"' "${TDIR}/collectd.toml"

# --- 3. schema test -----------------------------------------------------
run_wd schematest 60 ${AGENT} -schematest -config "${TOML}"
rc=$?
if [ ${rc} -eq 0 ]; then ok "schematest"; else
	ko "schematest: exit ${rc} ($(tail -1 ${TDIR}/schematest.out))"; fi

# --- 4. gather once (-test) ---------------------------------------------
# Proves the gopsutil FreeBSD collectors behind each input return data.
run_wd gather 90 ${AGENT} -test -config "${TOML}" \
	-input-filter cpu:mem:disk:swap:net:netstat
rc=$?
[ ${rc} -eq 0 ] || ko "-test: exit ${rc} ($(tail -1 ${TDIR}/gather.out))"
for _m in "cpu usage_idle" "mem used_percent" "disk used_percent" \
    "swap used_percent" "net bytes_recv" "netstat tcp_listen"; do
	set -- ${_m}
	if grep -Eq "^> $1,.* ([^ ]*,)?$2=[0-9.e+-]+" "${TDIR}/gather.out"; then
		ok "-test: $1 $2 gathered"
	else
		ko "-test: no $1 $2 sample"
	fi
done

# netstat must match the kernel counters netstat(1) prints, not lsof(8).
want=$(netstat -sp tcp | awk '/in LISTEN state/ {print $1}')
got=$(sed -nE 's/^> netstat.* ([^ ]*,)?tcp_listen=([0-9]+)i.*/\2/p' "${TDIR}/gather.out")
if [ -n "${got}" ] && [ "${got}" = "${want}" ]; then
	ok "-test: netstat tcp_listen ${got} = netstat -sp tcp"
else
	ko "-test: netstat tcp_listen '${got}' != netstat -sp tcp '${want}'"
fi
check "-test: no lsof error" sh -c "! grep -q lsof '${TDIR}/gather.out'"

# --- 5. configuration wizard ---------------------------------------------
# The port adds a freebsd OS choice that skips the Linux-only questions
# (journald, awslogs migration) and defaults CollectD to no.
WIZ=$(dirname "$0")/amazon-cloudwatch-agent_wizard.py
if command -v python3 >/dev/null && [ -f "${WIZ}" ]; then
	${SUDO} python3 -I "${WIZ}" /usr/local/bin/amazon-cloudwatch-agent-config-wizard \
		> "${TDIR}/wizard.out" 2>&1
	q() { grep "^Q|$1" "${TDIR}/wizard.out"; }
	check "wizard: exits 0" grep -qx 'EXIT|0' "${TDIR}/wizard.out"
	check "wizard: OS defaults to freebsd ([4])" \
		sh -c "grep '^Q|On which OS' '${TDIR}/wizard.out' | grep -q '|4\]*:*|'"
	check "wizard: no journald question" sh -c "! grep -q '^Q|.*journald' '${TDIR}/wizard.out'"
	check "wizard: no awslogs migration question" \
		sh -c "! grep -q '^Q|.*existing CloudWatch Log Agent' '${TDIR}/wizard.out'"
	check "wizard: CollectD defaults to no ([2])" \
		sh -c "grep '^Q|.*CollectD' '${TDIR}/wizard.out' | grep -q '|2\]*:*|'"
	check "wizard: config written to ${ETCDIR}" \
		${SUDO} grep -q '/var/log/messages' ${ETCDIR}/amazon-cloudwatch-agent.json
	check "wizard: no collectd in config" \
		sh -c "! ${SUDO} grep -q collectd ${ETCDIR}/amazon-cloudwatch-agent.json"
	${SUDO} rm -rf ${ETCDIR}/amazon-cloudwatch-agent.json ${ETCDIR}/backup-configs
else
	sk "wizard: needs python3 and ${WIZ}"
fi

# --- 6. rc.d service ----------------------------------------------------
run_wd nostart 30 ${SUDO} service ${RC_NAME} onestart
rc=$?
if [ ${rc} -ne 0 ] && grep -q 'no JSON configuration' ${TDIR}/nostart.out; then
	ok "service: refuses to start without a JSON config"
else
	ko "service: started without config (exit ${rc}: $(tail -1 ${TDIR}/nostart.out))"
fi

${SUDO} install -m 644 "${TDIR}/config.json" ${ETCDIR}/amazon-cloudwatch-agent.json
# Between two pipes, like "ssh host service ... start": cat only sees EOF
# once nothing holds the pipe, so a supervisor keeping stdio hangs here.
run_wd start 60 sh -c "echo | ${SUDO} service ${RC_NAME} onestart | cat"
rc=$?
[ ${rc} -eq 0 ] && ok "service: onestart exit 0" || \
	ko "service: onestart exit ${rc} ($(tail -1 ${TDIR}/start.out))"

if wait_for 30 agent_up; then
	ok "service: agent running"
else
	ko "service: agent not running ($(${SUDO} tail -3 ${LOGDIR}/amazon-cloudwatch-agent.log 2>/dev/null | tr '\n' ' '))"
fi
a=$(agent_pid); s=$(sup_pid)
check "service: supervisor pid ${s:-none} alive" alive "${s}"
check "service: agent is a child of the supervisor" \
	test "$(ps -o ppid= -p "${a:-0}" 2>/dev/null | tr -d ' ')" = "${s}"
check "service: agent runs as cwagent" \
	test "$(ps -o user= -p "${a:-0}" 2>/dev/null | tr -d ' ')" = cwagent
check "service: agent pidfile matches" \
	test "$(${SUDO} cat ${AGENT_PIDFILE} 2>/dev/null | tr -d '[:space:]')" = "${a}"
check "service: TOML generated in ${ETCDIR}" test -s ${ETCDIR}/amazon-cloudwatch-agent.toml
check "service: agent log written" ${SUDO} test -s ${LOGDIR}/amazon-cloudwatch-agent.log
check "service: status reports running" ${SUDO} service ${RC_NAME} onestatus
# daemon(8) without -f keeps the caller's stdio: "service start" over ssh
# never returns and a vanished pipe can SIGPIPE the supervisor.
check "service: supervisor stdio detached (no pipe on fd 0-2)" \
	sh -c "! ${SUDO} procstat -f ${s:-0} | awk '\$3 ~ /^[012]\$/ && \$4 == \"p\"' | grep -q ."
sleep 10
check "service: agent still alive after 10s" alive "${a}"
check "service: single agent" test "$(n_agent)" = 1

# daemon(8) -R 60: a killed agent is respawned within ~60s.
if [ -n "${a}" ]; then
	${SUDO} kill -9 "${a}"
	if wait_for 90 sh -c "p=\$(pgrep -f '${AGENT_RE}' | head -1); [ -n \"\$p\" ] && [ \"\$p\" != ${a} ]"; then
		ok "service: agent respawned after kill -9 ($(agent_pid))"
	else
		ko "service: agent not respawned within 90s"
	fi
	check "service: supervisor unchanged after respawn" test "$(sup_pid)" = "${s}"
else
	sk "service: respawn (no agent pid)"
fi

run_wd stop 60 ${SUDO} service ${RC_NAME} onestop
rc=$?
[ ${rc} -eq 0 ] && ok "service: onestop exit 0" || \
	ko "service: onestop exit ${rc} ($(tail -1 ${TDIR}/stop.out))"
check "service: no agent after stop" wait_for 15 agent_down
check "service: supervisor gone" sh -c "! ${SUDO} kill -0 ${s:-0} 2>/dev/null"

# --- 7. stop right after the agent starts -------------------------------
# A SIGTERM in the agent's first seconds used to cancel only reloadLoop's
# context while the OTel collector ran on context.Background(): the agent
# kept running and rc.subr waited forever (patch: cmd.ExecuteContext).
for _i in 1 2 3; do
	run_wd early-start 60 ${SUDO} service ${RC_NAME} onestart
	if ! wait_for 30 agent_up; then
		ko "early stop #${_i}: agent did not start"; continue
	fi
	s=$(sup_pid)
	run_wd early-stop 30 ${SUDO} service ${RC_NAME} onestop
	rc=$?
	if [ ${rc} -eq 0 ] && wait_for 15 agent_down; then
		ok "early stop #${_i}: stopped right after start"
	else
		ko "early stop #${_i}: onestop exit ${rc}, $(n_agent) agent(s) left"
		${SUDO} kill -9 ${s} $(agent_pid) 2>/dev/null
		wait_for 10 agent_down
	fi
done

echo "RESULT ${pass} passed, ${fail} failed, ${skip} skipped"
[ ${fail} -eq 0 ]
