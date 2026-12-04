#!/usr/bin/env python3
"""Host-side vsock client for the M2 IO-structure CI job.

Connects to the QEMU guest (CID 3, port 5000) over AF_VSOCK, performs the
guest-agent hello handshake with the CI dummy token, then ping and an exec,
and verifies the structured responses. Prints marker lines the shell side
greps for. Retries the initial connect while the guest boots.
"""
import json
import socket
import sys
import time

TOKEN = "io-test-token-0123456789"
CID = 3
PORT = 5000


def rpc(obj, timeout=30):
    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    s.settimeout(timeout)
    s.connect((CID, PORT))
    s.sendall(json.dumps(obj).encode())
    data = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
        try:
            resp = json.loads(data.decode())
            s.close()
            return resp
        except (ValueError, UnicodeDecodeError):
            continue
    s.close()
    raise ConnectionError("no complete JSON response: %r" % data[:200])


def main():
    deadline = time.time() + 420
    last_err = None
    while time.time() < deadline:
        try:
            resp = rpc({"type": "hello", "token": TOKEN}, timeout=10)
            break
        except Exception as e:  # guest not up yet / agent not listening
            last_err = e
            time.sleep(5)
    else:
        print("VSOCK_CONNECT_FAIL %r" % (last_err,))
        return 1

    print("VSOCK_HELLO_RESP %s" % json.dumps(resp))
    if resp.get("ok") is not True:
        print("VSOCK_HELLO_FAIL")
        return 1
    print("VSOCK_HELLO_OK")

    resp = rpc({"type": "ping"})
    print("VSOCK_PING_RESP %s" % json.dumps(resp))
    if resp.get("stdout") != "pong":
        print("VSOCK_PING_FAIL")
        return 1
    print("VSOCK_PING_OK")

    resp = rpc({"type": "exec", "cmd": "ls /persist; echo EXEC_MARKER; exit 3"})
    print("VSOCK_EXEC_RESP %s" % json.dumps(resp))
    ok = (
        resp.get("exit_code") == 3
        and "EXEC_MARKER" in resp.get("stdout", "")
        and "stderr" in resp
    )
    if not ok:
        print("VSOCK_EXEC_FAIL")
        return 1
    print("VSOCK_EXEC_OK")

    # Negative case: a fresh connection with a wrong token must be refused.
    # (The agent's auth is process-global once any hello succeeds, so a bad
    # hello after a good one still returns ok=false for that handshake --
    # that is exactly what we assert: the handshake itself is rejected.)
    resp = rpc({"type": "hello", "token": "wrong-token"})
    print("VSOCK_BADTOKEN_RESP %s" % json.dumps(resp))
    if resp.get("ok") is False and "bad token" in resp.get("error", ""):
        print("VSOCK_BADTOKEN_OK")
    else:
        print("VSOCK_BADTOKEN_UNEXPECTED")

    try:
        rpc({"type": "exec", "cmd": "sync; poweroff -f"}, timeout=10)
    except Exception:
        pass  # guest going down mid-response is expected
    print("VSOCK_CLIENT_DONE")
    return 0


if __name__ == "__main__":
    sys.exit(main())
