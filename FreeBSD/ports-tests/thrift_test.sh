#!/bin/sh
# devel/thrift + devel/thrift-cpp + devel/thrift-c_glib regression test.
#
# Installs the freshly-built packages, then:
#   1. compiles a small IDL with the thrift compiler (--gen cpp, --gen c_glib),
#   2. builds a C++ server (libthrift) plus a C++ and a c_glib client
#      (libthrift_c_glib) from the generated code,
#   3. round-trips calls over 127.0.0.1 TCP for the binary and compact
#      protocols: struct echo (i64, string, list<i32>), i64 add, and a
#      declared exception.
# The c_glib client against the C++ server also proves wire compatibility.
# No network beyond loopback; sudo only for pkg install/delete.
set -eu

JAIL=builder
TREE=official
PKGDIR=/usr/local/poudriere/data/packages/${JAIL}-${TREE}/.latest/All
PORTS="thrift thrift-cpp thrift-c_glib"
WORKDIR=$(mktemp -d -t thrift-test)
SRV_PID=

INSTALLED_BY_US=
cleanup() {
	[ -n "${SRV_PID}" ] && kill "${SRV_PID}" 2>/dev/null || true
	rm -rf "${WORKDIR}"
	for p in ${INSTALLED_BY_US}; do
		if [ -n "$(pkg query '%rn' "${p}" 2>/dev/null)" ]; then
			echo "Leaving ${p} installed (other packages depend on it)"
		else
			sudo pkg delete -y "${p}" >/dev/null 2>&1 || true
		fi
	done
	# thrift-cpp and thrift-c_glib both ship include/thrift/config.h; deleting
	# c_glib removes it from under thrift-cpp, so reinstall thrift-cpp.
	if pkg info -e thrift-cpp && [ ! -f /usr/local/include/thrift/config.h ]; then
		sudo pkg install -fy "$(ls -t ${PKGDIR}/thrift-cpp-[0-9]*.pkg | head -1)" >/dev/null
	fi
}
trap cleanup EXIT INT TERM

# 1. Install fresh packages
for p in ${PORTS}; do
	pkgfile=$(ls -t ${PKGDIR}/${p}-[0-9]*.pkg 2>/dev/null | head -1)
	[ -n "${pkgfile}" ] || { echo "FAIL  no ${p}-*.pkg in ${PKGDIR}"; exit 1; }
	pkg info -e "${p}" || INSTALLED_BY_US="${p} ${INSTALLED_BY_US}"
	sudo pkg install -fy "${pkgfile}" >/dev/null
done

# 2. Versions: compiler, C++ and c_glib packages must agree with each other
#    and with what the compiler reports.
VER=$(pkg query '%v' thrift | sed -E 's/[_,].*//')
for p in thrift-cpp thrift-c_glib; do
	v=$(pkg query '%v' "${p}" | sed -E 's/[_,].*//')
	[ "${v}" = "${VER}" ] || { echo "FAIL  ${p} ${v} != thrift ${VER}"; exit 1; }
done
CVER=$(thrift --version | awk '{print $3}')
[ "${CVER}" = "${VER}" ] || { echo "FAIL  thrift --version ${CVER} != pkg ${VER}"; exit 1; }
echo "PASS  thrift, thrift-cpp, thrift-c_glib all ${VER}"

cd "${WORKDIR}"

# 3. IDL + code generation (uuid omitted: the c_glib generator has no uuid)
cat > t.thrift <<'EOF'
namespace cpp rt
struct Item {
  1: i64 id,
  2: string name,
  3: list<i32> vals,
}
exception Boom { 1: string why }
service Echo {
  Item echo(1: Item it),
  i64 add(1: i64 a, 2: i64 b),
  void fail(1: string why) throws (1: Boom b),
}
EOF
thrift --gen cpp --gen c_glib -o . t.thrift
test -f gen-cpp/Echo.cpp && test -f gen-c_glib/echo.c
echo "PASS  thrift compiler generated cpp and c_glib code"

# 4. C++ server: writes the bound port to a file once listening.
cat > server.cpp <<'EOF'
#include <cstdio>
#include <cstring>
#include <memory>
#include <thrift/protocol/TBinaryProtocol.h>
#include <thrift/protocol/TCompactProtocol.h>
#include <thrift/server/TSimpleServer.h>
#include <thrift/transport/TBufferTransports.h>
#include <thrift/transport/TServerSocket.h>
#include "gen-cpp/Echo.h"
using namespace apache::thrift;
using namespace apache::thrift::protocol;
using namespace apache::thrift::server;
using namespace apache::thrift::transport;

struct Handler : rt::EchoIf {
  void echo(rt::Item& r, const rt::Item& it) override {
    r = it;
    r.id = it.id + 1;
    r.name = "srv:" + it.name;
  }
  int64_t add(int64_t a, int64_t b) override { return a + b; }
  void fail(const std::string& why) override {
    rt::Boom b;
    b.why = "boom:" + why;
    throw b;
  }
};

struct Ready : TServerEventHandler {
  std::shared_ptr<TServerSocket> sock;
  const char* file;
  void preServe() override {
    FILE* f = fopen(file, "w");
    fprintf(f, "%d\n", sock->getPort());
    fclose(f);
  }
};

int main(int argc, char** argv) {
  bool compact = argc > 2 && strcmp(argv[2], "compact") == 0;
  auto sock = std::make_shared<TServerSocket>("127.0.0.1", 0);
  std::shared_ptr<TProtocolFactory> pf;
  if (compact)
    pf = std::make_shared<TCompactProtocolFactory>();
  else
    pf = std::make_shared<TBinaryProtocolFactory>();
  TSimpleServer srv(std::make_shared<rt::EchoProcessor>(std::make_shared<Handler>()),
                    sock, std::make_shared<TBufferedTransportFactory>(), pf);
  auto ev = std::make_shared<Ready>();
  ev->sock = sock;
  ev->file = argv[1];
  srv.setServerEventHandler(ev);
  srv.serve();
  return 0;
}
EOF

cat > client.cpp <<'EOF'
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <thrift/protocol/TBinaryProtocol.h>
#include <thrift/protocol/TCompactProtocol.h>
#include <thrift/transport/TBufferTransports.h>
#include <thrift/transport/TSocket.h>
#include "gen-cpp/Echo.h"
using namespace apache::thrift::protocol;
using namespace apache::thrift::transport;

int main(int argc, char** argv) {
  auto sock = std::make_shared<TSocket>("127.0.0.1", atoi(argv[1]));
  sock->setRecvTimeout(5000);
  auto tr = std::make_shared<TBufferedTransport>(sock);
  std::shared_ptr<TProtocol> p;
  if (strcmp(argv[2], "compact") == 0)
    p = std::make_shared<TCompactProtocol>(tr);
  else
    p = std::make_shared<TBinaryProtocol>(tr);
  rt::EchoClient c(p);
  tr->open();
  if (c.add(40, 2) != 42) { puts("add mismatch"); return 1; }
  rt::Item in, out;
  in.id = 1LL << 40;
  in.name = "cpp";
  in.vals = {1, -2, 2147483647};
  c.echo(out, in);
  if (out.id != in.id + 1 || out.name != "srv:cpp" || out.vals != in.vals) {
    puts("echo mismatch");
    return 1;
  }
  try {
    c.fail("x");
    puts("no exception");
    return 1;
  } catch (const rt::Boom& b) {
    if (b.why != "boom:x") { puts("bad exception payload"); return 1; }
  }
  tr->close();
  return 0;
}
EOF

cat > client_glib.c <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <thrift/c_glib/protocol/thrift_binary_protocol.h>
#include <thrift/c_glib/protocol/thrift_compact_protocol.h>
#include <thrift/c_glib/transport/thrift_buffered_transport.h>
#include <thrift/c_glib/transport/thrift_socket.h>
#include "gen-c_glib/echo.h"

#define CHECK(c, msg) do { if (!(c)) { fprintf(stderr, "%s: %s\n", msg, \
	err ? err->message : "mismatch"); return 1; } } while (0)

int main(int argc, char **argv) {
  GError *err = NULL;
  GType ptype = strcmp(argv[2], "compact") == 0 ?
      THRIFT_TYPE_COMPACT_PROTOCOL : THRIFT_TYPE_BINARY_PROTOCOL;
  ThriftSocket *sock = g_object_new(THRIFT_TYPE_SOCKET, "hostname", "127.0.0.1",
      "port", atoi(argv[1]), NULL);
  ThriftTransport *tr = g_object_new(THRIFT_TYPE_BUFFERED_TRANSPORT,
      "transport", sock, NULL);
  ThriftProtocol *p = g_object_new(ptype, "transport", tr, NULL);
  CHECK(thrift_transport_open(tr, &err), "open");
  EchoIf *c = g_object_new(TYPE_ECHO_CLIENT, "input_protocol", p,
      "output_protocol", p, NULL);

  gint64 sum = 0;
  CHECK(echo_if_add(c, &sum, 40, 2, &err) && sum == 42, "add");

  Item *in = g_object_new(TYPE_ITEM, "id", (gint64)1 << 40, "name", "glib", NULL);
  gint32 v[] = {1, -2, 2147483647};
  g_array_append_vals(in->vals, v, 3);
  in->__isset_vals = TRUE;
  Item *out = g_object_new(TYPE_ITEM, NULL);
  CHECK(echo_if_echo(c, &out, in, &err), "echo");
  CHECK(out->id == in->id + 1 && strcmp(out->name, "srv:glib") == 0 &&
      out->vals->len == 3 &&
      g_array_index(out->vals, gint32, 0) == 1 &&
      g_array_index(out->vals, gint32, 1) == -2 &&
      g_array_index(out->vals, gint32, 2) == 2147483647, "echo payload");

  Boom *b = NULL;
  gboolean ok = echo_if_fail(c, "x", &b, &err);
  CHECK(!ok && b != NULL, "fail: no exception");
  gchar *why = NULL;
  g_object_get(b, "why", &why, NULL);
  if (strcmp(why, "boom:x") != 0) { fprintf(stderr, "bad exception payload\n"); return 1; }
  g_free(why);
  g_clear_error(&err);

  thrift_transport_close(tr, NULL);
  g_object_unref(b); g_object_unref(out); g_object_unref(in);
  g_object_unref(c); g_object_unref(p); g_object_unref(tr); g_object_unref(sock);
  return 0;
}
EOF

# 5. Build.  thrift-c_glib ships no pkg-config file; link it explicitly.
CXXFLAGS="-std=c++17 -I/usr/local/include $(pkgconf --cflags thrift)"
CXXLIBS="$(pkgconf --libs thrift)"
c++ ${CXXFLAGS} -o server server.cpp gen-cpp/Echo.cpp gen-cpp/t_types.cpp ${CXXLIBS}
c++ ${CXXFLAGS} -o client client.cpp gen-cpp/Echo.cpp gen-cpp/t_types.cpp ${CXXLIBS}
cc -I/usr/local/include -I. $(pkgconf --cflags glib-2.0 gobject-2.0) \
	-o client_glib client_glib.c gen-c_glib/echo.c gen-c_glib/t_types.c \
	-L/usr/local/lib -lthrift_c_glib $(pkgconf --libs glib-2.0 gobject-2.0)
for b in server client client_glib; do
	ldd "${b}" | grep "libthrift.*${VER}\|libthrift_c_glib" >/dev/null || {
		echo "FAIL  ${b} not linked against thrift ${VER} libraries"; exit 1; }
done
echo "PASS  C++ server/client and c_glib client built and linked"

# 6. Round-trips per protocol.
for proto in binary compact; do
	rm -f port
	./server port "${proto}" &
	SRV_PID=$!
	i=0
	while [ ! -s port ]; do
		i=$((i + 1))
		[ ${i} -le 50 ] || { echo "FAIL  ${proto} server did not start"; exit 1; }
		sleep 0.1
	done
	PORT=$(cat port)
	[ "${PORT}" -gt 0 ] || { echo "FAIL  server reported port ${PORT}"; exit 1; }
	./client "${PORT}" "${proto}"
	echo "PASS  ${proto}: C++ client <-> C++ server (echo, add, exception)"
	./client_glib "${PORT}" "${proto}"
	echo "PASS  ${proto}: c_glib client <-> C++ server (echo, add, exception)"
	kill "${SRV_PID}"
	wait "${SRV_PID}" 2>/dev/null || true
	SRV_PID=
done

echo "PASS  thrift ${VER}"
