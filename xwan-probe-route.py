#!/usr/bin/env python3
"""Check HTTPS over a specific xwan policy route, without changing routing."""
import http.client
import socket
import ssl
import sys
from urllib.parse import urlsplit

mark = int(sys.argv[1])
context = ssl.create_default_context()
for url in sys.argv[2:]:
    target = urlsplit(url)
    if target.scheme != "https" or not target.hostname:
        continue
    path = target.path or "/"
    if target.query:
        path += "?" + target.query
    try:
        address = socket.gethostbyname(target.hostname)
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as raw:
            raw.settimeout(5)
            raw.setsockopt(socket.SOL_SOCKET, socket.SO_MARK, mark)
            raw.connect((address, target.port or 443))
            with context.wrap_socket(raw, server_hostname=target.hostname) as tls:
                tls.sendall((
                    f"GET {path} HTTP/1.1\r\nHost: {target.hostname}\r\n"
                    "Connection: close\r\nUser-Agent: xwan-health\r\n\r\n"
                ).encode("ascii"))
                response = http.client.HTTPResponse(tls)
                response.begin()
                if response.status == 200:
                    sys.exit(0)
    except (OSError, ValueError, http.client.HTTPException):
        continue
sys.exit(1)
