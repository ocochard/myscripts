#!/bin/sh
# dns/nextdns regression test: install the poudriere package, check the
# proxy answers DNS, then drive the rc.d service that "nextdns install"
# generates (upstream host/service/bsd template, not a port USE_RC_SUBR
# file) through install / status / restart / reload / crash / stop /
# uninstall.
#
# Runs on the host as root (via sudo): the service writes
# /usr/local/etc/rc.d/nextdns, /etc/rc.conf.d/nextdns and
# /var/run/nextdns.{pid,sock}. The proxy listens on 127.0.0.1:5353
# only, with its config in a temp dir, and never runs "activate", so
# the host resolver is untouched (asserted at the end).
#
# Refuses to run when a nextdns service or process already exists. A
# package installed without a service is upgraded and kept installed;
# its /usr/local/etc/nextdns.conf is never read or written.
# DNS checks need Internet access to the NextDNS anycast resolvers; if
# unreachable they report SKIP and the lifecycle checks still run.
#
# Do not wrap in timeout(1): it is a process reaper, so the daemon(8)
# supervisor reparents to it instead of init and timeout(1) then waits on
# and signals the service tree (restart kills this script).
#
# Exit: 0 all PASS (SKIP allowed), 1 any FAIL, 2 setup failure.
set -u

PORT_NAME=nextdns
JAIL=${JAIL:-builder}
TREE=${TREE:-official}
PKGDIR=/usr/local/poudriere/data/packages/${JAIL}-${TREE}/.latest/All
SUDO=${SUDO:-sudo}
BIN=/usr/local/sbin/nextdns
RCD=/usr/local/etc/rc.d/nextdns
RCCONF=/etc/rc.conf.d/nextdns
PIDFILE=/var/run/nextdns.pid
LADDR=127.0.0.1
LPORT=5353
LPORT2=5354
TDIR=$(mktemp -d /tmp/nextdns-test.XXXXXX)
CONF=${TDIR}/nextdns.conf

pass=0 fail=0 skip=0
ok()   { pass=$((pass + 1)); echo "PASS  $*"; }
ko()   { fail=$((fail + 1)); echo "FAIL  $*"; }
sk()   { skip=$((skip + 1)); echo "SKIP  $*"; }
die()  { echo "EXIT: $*" >&2; exit 2; }
check() { # description command...
	_d=$1; shift
	if "$@" >/dev/null 2>&1; then ok "${_d}"; else ko "${_d}"; fi
}

cleanup() {
	${SUDO} pkill -9 -f 'nextdns: daemon' 2>/dev/null || true
	${SUDO} pkill -9 -x nextdns 2>/dev/null || true
	${SUDO} rm -f "${RCD}" "${RCCONF}" "${PIDFILE}" /var/run/nextdns.sock
	rm -rf "${TDIR}"
	# Keep a package that was installed before the test (now upgraded).
	[ -n "${PREINSTALLED}" ] || \
		${SUDO} pkg delete -y "${PORT_NAME}" >/dev/null 2>&1 || true
}

# --- guards ------------------------------------------------------------
[ -e "${RCD}" ] && die "${RCD} exists: refusing to touch a real install"
[ -e "${RCCONF}" ] && die "${RCCONF} exists: refusing to touch a real install"
pgrep -x nextdns >/dev/null && die "a nextdns process is running"
[ -e /etc/resolv.conf.nextdns-bak ] && \
	die "/etc/resolv.conf.nextdns-bak exists: uninstall would restore it"
sockstat -4l -P udp -p ${LPORT} | grep -q ":${LPORT} " && \
	die "udp ${LPORT} busy"
sockstat -4l -P udp -p ${LPORT2} | grep -q ":${LPORT2} " && \
	die "udp ${LPORT2} busy"

PKG=$(ls -t ${PKGDIR}/${PORT_NAME}-[0-9]*.pkg 2>/dev/null | head -1)
[ -n "${PKG}" ] || die "no ${PORT_NAME} package in ${PKGDIR}"
PREINSTALLED=$(pkg query %n-%v "${PORT_NAME}" 2>/dev/null || true)
trap cleanup EXIT
trap 'exit 2' INT TERM
RESOLV_SUM=$(sha256 -q /etc/resolv.conf)

${SUDO} pkg install -fy "${PKG}" >/dev/null || die "pkg install ${PKG}"
echo "INFO  testing ${PKG##*/}${PREINSTALLED:+ (was ${PREINSTALLED}, kept installed)}"

# --- helpers -----------------------------------------------------------
NET=0
timeout 5 drill @45.90.28.0 example.com A 2>/dev/null | \
	grep -q 'rcode: NOERROR' && NET=1

dns_query() { # port -> 0 if an answer comes back
	timeout 10 drill -p "$1" @${LADDR} example.com A 2>/dev/null | \
		grep -q 'ANSWER: [1-9]'
}
dns_check() { # description [port]
	_p=${2:-${LPORT}}
	if [ ${NET} -eq 0 ]; then sk "$1 (no Internet)"; return; fi
	# The proxy can take a moment after restart to warm up its upstream.
	for _i in 1 2 3 4 5; do
		dns_query "${_p}" && { ok "$1"; return; }
		sleep 1
	done
	ko "$1"
}
sup_pid()   { ${SUDO} cat ${PIDFILE} 2>/dev/null | tr -d '[:space:]'; }
child_pid() { _s=$(sup_pid); [ -n "${_s}" ] && pgrep -P "${_s}" -x nextdns; }
n_sup()     { pgrep -f 'nextdns: daemon' | wc -l | tr -d ' '; }
n_child()   { pgrep -x nextdns | wc -l | tr -d ' '; }
listening() { sockstat -4l -P udp -p "$1" | grep -q ":$1 "; }
alive()     { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
wait_for() { # seconds command...
	_n=$1; shift
	while [ "${_n}" -gt 0 ]; do
		"$@" >/dev/null 2>&1 && return 0
		sleep 1; _n=$((_n - 1))
	done
	return 1
}
single_instance() { [ "$(n_sup)" = 1 ] && [ "$(n_child)" = 1 ]; }
# Run a service action with a watchdog (not timeout(1), see header). A
# hang is the known failure: a SIGTERM lost by the proxy during its 5s
# startup wait leaves rc.subr in pwait(1) forever. On a hang, report it
# and send the proxy a second SIGTERM so the run can go on.
SVC_WAIT=40
svc() { # label command...
	_l=$1; shift
	"$@" > ${TDIR}/svc.log 2>&1 &
	_j=$!
	_n=${SVC_WAIT}
	while [ ${_n} -gt 0 ] && kill -0 ${_j} 2>/dev/null; do
		sleep 1; _n=$((_n - 1))
	done
	if kill -0 ${_j} 2>/dev/null; then
		ko "$_l: hung > ${SVC_WAIT}s (SIGTERM lost by proxy?)"
		_c=$(child_pid); [ -n "${_c}" ] && ${SUDO} kill -TERM "${_c}"
		wait_for 20 sh -c "! kill -0 ${_j}"
	fi
	wait ${_j} 2>/dev/null
	_rc=$?
	[ ${_rc} -eq 0 ] || ko "$_l: exit ${_rc} ($(head -1 ${TDIR}/svc.log))"
	return ${_rc}
}
# Assert a restart replaced both the daemon(8) supervisor and the proxy.
check_restarted() { # label old_sup old_child
	_ns=$(sup_pid); _nc=$(child_pid)
	if [ -n "${_ns}" ] && [ "${_ns}" != "$2" ] && ! alive "$2"; then
		ok "$1: new supervisor pid ($2 -> ${_ns})"
	else
		ko "$1: supervisor pid not replaced ($2 -> ${_ns:-none})"
	fi
	if [ -n "${_nc}" ] && [ "${_nc}" != "$3" ] && ! alive "$3"; then
		ok "$1: new proxy pid ($3 -> ${_nc})"
	else
		ko "$1: proxy pid not replaced ($3 -> ${_nc:-none})"
	fi
	if single_instance; then
		ok "$1: single instance"
	else
		ko "$1: $(n_sup) supervisor(s), $(n_child) proxy process(es)"
	fi
	check "$1: status running" sh -c "[ \"\$(${SUDO} ${BIN} status)\" = running ]"
	dns_check "$1: answers DNS"
}

# --- 1. version ----------------------------------------------------------
want=$(pkg query %v ${PORT_NAME} | sed 's/[_,].*//')
got=$(${BIN} version 2>&1)
case "${got}" in
*"${want}"*) ok "version ${want}" ;;
*) ko "version: want ${want}, got '${got}'" ;;
esac

# --- 2. foreground proxy --------------------------------------------------
: > "${CONF}"
${BIN} run -config-file "${CONF}" -listen ${LADDR}:${LPORT} \
	-control ${TDIR}/fg.sock > ${TDIR}/fg.log 2>&1 &
fg=$!
if wait_for 15 listening ${LPORT}; then
	ok "foreground: listening on ${LADDR}:${LPORT}"
else
	ko "foreground: not listening on ${LADDR}:${LPORT} ($(tail -1 ${TDIR}/fg.log))"
fi
dns_check "foreground: answers DNS"
kill -TERM ${fg} 2>/dev/null
if wait_for 10 sh -c "! kill -0 ${fg}"; then
	ok "foreground: exits on SIGTERM"
else
	ko "foreground: still running after SIGTERM"; kill -9 ${fg} 2>/dev/null
fi
wait ${fg} 2>/dev/null

# --- 3. service install ---------------------------------------------------
if ${SUDO} ${BIN} install -config-file "${CONF}" \
	-listen ${LADDR}:${LPORT} > ${TDIR}/install.log 2>&1; then
	ok "install: exit 0"
else
	ko "install: $(cat ${TDIR}/install.log)"
fi
check "install: rc.d script created" test -x ${RCD}
check "install: ${RCCONF} enables service" \
	grep -q '^nextdns_enable="YES"' ${RCCONF}
check "install: listen saved in config" \
	grep -q "^listen ${LADDR}:${LPORT}\$" "${CONF}"
wait_for 10 listening ${LPORT}
check "install: pidfile written" test -n "$(sup_pid)"
[ "$(ps -o ppid= -p "$(sup_pid)" | tr -d ' ')" = 1 ] || \
	die "daemon(8) not reparented to init: run me outside timeout(1)/reapers"
check "install: proxy is a child of daemon(8)" test -n "$(child_pid)"
check "install: single instance" single_instance
check "install: nextdns status = running" \
	sh -c "[ \"\$(${SUDO} ${BIN} status)\" = running ]"
check "install: service onestatus" ${SUDO} service nextdns onestatus
dns_check "install: answers DNS"

# --- 4. restarts ------------------------------------------------------------
s=$(sup_pid); c=$(child_pid)
svc "service restart" ${SUDO} service nextdns restart
check_restarted "service restart" "$s" "$c"

s=$(sup_pid); c=$(child_pid)
svc "nextdns restart" ${SUDO} ${BIN} restart
check_restarted "nextdns restart" "$s" "$c"

s=$(sup_pid); c=$(child_pid)
# Each restart lands inside the previous proxy's 5s startup wait.
for i in 1 2 3; do svc "back-to-back restart $i" ${SUDO} service nextdns restart; done
check_restarted "3x back-to-back restart" "$s" "$c"

# A restart must apply a config change: move the listener to LPORT2.
${SUDO} sed -i '' "s/^listen .*/listen ${LADDR}:${LPORT2}/" "${CONF}"
s=$(sup_pid); c=$(child_pid)
svc "restart (config change)" ${SUDO} service nextdns restart
wait_for 10 listening ${LPORT2}
check "restart applies config: listening on ${LPORT2}" listening ${LPORT2}
check "restart applies config: ${LPORT} released" sh -c "! sockstat -4l -P udp -p ${LPORT} | grep -q ':${LPORT} '"
dns_check "restart applies config: answers DNS on ${LPORT2}" ${LPORT2}
${SUDO} sed -i '' "s/^listen .*/listen ${LADDR}:${LPORT}/" "${CONF}"
svc "restart (config back)" ${SUDO} service nextdns restart
wait_for 10 listening ${LPORT}

# --- 5. reload ----------------------------------------------------------------
# The generated rc.d script has no reload (proxy ignores SIGHUP, daemon(8)
# only uses it with -H): rc.subr must reject it and leave the service as is.
s=$(sup_pid); c=$(child_pid)
if ${SUDO} service nextdns reload > ${TDIR}/reload.log 2>&1; then
	ko "service reload: accepted, but no reload handler exists"
else
	ok "service reload: rejected ($(head -1 ${TDIR}/reload.log))"
fi
check "after reload: same supervisor and proxy" \
	test "$(sup_pid) $(child_pid)" = "$s $c"
check "after reload: single instance" single_instance
check "after reload: status running" \
	sh -c "[ \"\$(${SUDO} ${BIN} status)\" = running ]"
dns_check "after reload: answers DNS"

# --- 6. supervision: daemon(8) -r respawns a killed proxy -------------------
s=$(sup_pid); c=$(child_pid)
${SUDO} kill -9 "$c"
if wait_for 10 sh -c "p=\$(pgrep -P $s -x nextdns) && [ \"\$p\" != $c ]"; then
	ok "crash: daemon(8) respawned the proxy"
else
	ko "crash: proxy not respawned"
fi
check "crash: supervisor unchanged" test "$(sup_pid)" = "$s"
dns_check "crash: answers DNS"

# --- 7. stop / start ------------------------------------------------------------
s=$(sup_pid); c=$(child_pid)
svc "service stop" ${SUDO} service nextdns stop
check "stop: supervisor gone" sh -c "! kill -0 $s"
check "stop: proxy gone" sh -c "! kill -0 $c"
check "stop: no nextdns process" sh -c "! pgrep -x nextdns"
check "stop: udp ${LPORT} released" sh -c "! sockstat -4l -P udp -p ${LPORT} | grep -q ':${LPORT} '"
check "stop: nextdns status = stopped" \
	sh -c "[ \"\$(${SUDO} ${BIN} status)\" = stopped ]"
check "stop: service onestatus fails" sh -c "! ${SUDO} service nextdns onestatus"
svc "service start" ${SUDO} service nextdns start
wait_for 10 listening ${LPORT}
check "start after stop: single instance" single_instance
dns_check "start after stop: answers DNS"

# --- 8. uninstall -----------------------------------------------------------------
s=$(sup_pid); c=$(child_pid)
svc "nextdns uninstall" ${SUDO} ${BIN} uninstall
check "uninstall: rc.d script removed" test ! -e ${RCD}
check "uninstall: ${RCCONF} removed" test ! -e ${RCCONF}
check "uninstall: service stopped" sh -c "! pgrep -x nextdns"

# --- 9. host untouched ---------------------------------------------------------------
check "/etc/resolv.conf unchanged" test "$(sha256 -q /etc/resolv.conf)" = "${RESOLV_SUM}"

echo "RESULT  pass=${pass} fail=${fail} skip=${skip}"
[ ${fail} -eq 0 ]
