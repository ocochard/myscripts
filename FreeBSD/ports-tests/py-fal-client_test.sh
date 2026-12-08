#!/bin/sh
# misc/py-fal-client smoke test.
#
# Installs the freshly-built py3XX-fal-client package from the poudriere
# builder, checks the version, then drives SyncClient.run() and
# AsyncClient.run() through the real request path with httpx.MockTransport
# swapped in for the backup-domain transport: URL, auth header, tags
# header, JSON body and response decoding.  Also builds the wss:// SSL
# context (httpx + certifi) and round-trips msgpack.  No network, no key.
set -eu

PORT_BASE=fal-client
JAIL=builder
TREE=official
PKGDIR=/usr/local/poudriere/data/packages/${JAIL}-${TREE}/.latest/All

PKG=$(ls -t ${PKGDIR}/py3*-${PORT_BASE}-*.pkg 2>/dev/null | head -1)
[ -n "${PKG}" ] || {
	echo "FAIL  no py3*-${PORT_BASE}-*.pkg in ${PKGDIR}"
	exit 1
}
PORT_NAME=$(basename "${PKG}" | sed -E 's/-[0-9].*$//')  # py3XX-fal-client
PYTHON=python$(echo "${PORT_NAME}" | sed -E 's/^py([0-9])([0-9]+)-.*/\1.\2/')

PREEXISTED=0
HAS_REVDEPS=0

cleanup() {
	if [ "${HAS_REVDEPS}" = 1 ]; then
		echo "Leaving ${PORT_NAME} installed (other packages depend on it)"
	elif [ "${PREEXISTED}" = 0 ]; then
		sudo pkg delete -y "${PORT_NAME}" 2>/dev/null || true
	else
		echo "Leaving ${PORT_NAME} installed (was present before test)"
	fi
}
trap cleanup EXIT INT TERM

if pkg info -E "${PORT_NAME}" >/dev/null 2>&1; then
	PREEXISTED=1
fi
if [ -n "$(pkg query '%rn-%rv' ${PORT_NAME} 2>/dev/null)" ]; then
	HAS_REVDEPS=1
	echo "Note: ${PORT_NAME} has reverse dependencies, will not uninstall:"
	pkg query '  %rn-%rv' "${PORT_NAME}" 2>/dev/null
fi

echo "Installing ${PKG}"
sudo pkg install -fy "${PKG}"

PKG_VER=$(pkg query '%v' ${PORT_NAME})
PY_VER=$(${PYTHON} -I -c 'import fal_client; print(fal_client.__version__)')
echo "Package version: ${PKG_VER}   fal_client.__version__: ${PY_VER}"
[ "${PKG_VER%_*}" = "${PY_VER}" ] || {
	echo "FAIL  version mismatch (pkg=${PKG_VER} module=${PY_VER})"
	exit 1
}

${PYTHON} -I - <<'PY'
import asyncio
import json

import httpx
import fal_client
import fal_client.client as fc
from fal_client._headers import TAGS_HEADER

seen = []

def handler(request: httpx.Request) -> httpx.Response:
    seen.append(request)
    body = json.loads(request.content)
    return httpx.Response(200, json={"echo": body, "path": request.url.path})

fc.BackupDomainTransport = lambda: httpx.MockTransport(handler)
fc.AsyncBackupDomainTransport = lambda: httpx.MockTransport(handler)

def check(req, out, args):
    assert req.method == "POST", req.method
    assert req.url.host == fc.FAL_RUN_HOST, req.url
    assert req.url.path == "/fal-ai/fake-app/sub", req.url.path
    assert req.headers["authorization"] == "Key fake-id:fake-secret"
    assert req.headers[TAGS_HEADER] == "env=test"
    assert out == {"echo": args, "path": "/fal-ai/fake-app/sub"}, out

args = {"prompt": "hello", "n": 2}
out = fal_client.SyncClient(key="fake-id:fake-secret").run(
    "fal-ai/fake-app", args, path="sub", tags={"env": "test"})
check(seen[-1], out, args)
print("PASS  SyncClient.run request/response via MockTransport")

async def arun():
    c = fal_client.AsyncClient(key="fake-id:fake-secret")
    return await c.run("fal-ai/fake-app", args, path="sub",
                       tags={"env": "test"})
out = asyncio.run(arun())
check(seen[-1], out, args)
print("PASS  AsyncClient.run request/response via MockTransport")

ctx = httpx.create_ssl_context()
assert ctx.get_ca_certs() or ctx.cert_store_stats()["x509_ca"] > 0
print("PASS  wss:// SSL context has CA certs")

msg = {"a": [1, 2, 3], "b": b"\x00\x01"}
assert fc.msgpack_decode_message(fc.msgpack_encode_message(msg)) == msg
uri = fal_client.encode(b"abc", "text/plain")
assert uri == "data:text/plain;base64,YWJj", uri
print("PASS  msgpack round-trip and data-URI encode")
PY

echo "PASS  py-fal-client ${PKG_VER}"
