#!/usr/bin/env python3
"""Minimal vppctl client for the Kubernetes HPA validation runtime."""
import socket
import sys


def main():
    sock_path = "/run/vpp/cli.sock"
    args = sys.argv[1:]
    if len(args) >= 2 and args[0] == "-s":
        sock_path = args[1]
        args = args[2:]
    cmd = " ".join(args).strip()
    if not cmd:
        sys.exit(1)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(5.0)
    try:
        s.connect(sock_path)
        s.sendall(cmd.encode("utf-8"))
        chunks = []
        while True:
            buf = s.recv(65536)
            if not buf:
                break
            chunks.append(buf)
        sys.stdout.write(b"".join(chunks).decode("utf-8"))
    except OSError as e:
        sys.stderr.write(f"vppctl: {e}\n")
        sys.exit(1)
    finally:
        s.close()


if __name__ == "__main__":
    main()
