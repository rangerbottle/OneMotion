"""An opt-in HTTPS listener serving only the phone sync API, never the development server."""
import asyncio
from contextlib import nullcontext
from datetime import datetime, timedelta, timezone
import ipaddress
from pathlib import Path
import re
import socket
import subprocess
import sys
from urllib.parse import urlsplit

from fastapi import HTTPException
import uvicorn

from app.core.storage import atomic_write
from . import account


def local_address():
    addresses = []
    if sys.platform == "darwin":
        for interface in ("en0", "en1", "en2"):
            try:
                addresses.append(subprocess.check_output(
                    ["/usr/sbin/ipconfig", "getifaddr", interface], text=True,
                    stderr=subprocess.DEVNULL, timeout=2).strip())
            except (OSError, subprocess.SubprocessError):
                continue
    try:
        addresses.extend(socket.gethostbyname_ex(socket.gethostname())[2])
    except OSError:
        pass
    for address in addresses:
        try:
            ip = ipaddress.IPv4Address(address)
        except ValueError:
            continue
        if any(ip in ipaddress.ip_network(block) for block in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")):
            return str(ip)
    raise HTTPException(503, "Connect the Mac to Wi-Fi")


def hostname(address):
    # Bonjour keeps the invitation usable after a router changes the Mac's IP.
    if sys.platform == "darwin" and not ipaddress.ip_address(address).is_loopback:
        try:
            host = subprocess.check_output(["/usr/sbin/scutil", "--get", "LocalHostName"],
                                           text=True, timeout=2).strip()
            if re.fullmatch(r"[a-zA-Z0-9-]{1,63}", host):
                return host.lower()+".local"
        except (OSError, subprocess.SubprocessError):
            pass
    return address


def identity(folder: Path, host: str):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID
    cert = folder / "lan.pem"
    key = folder / "lan.key"
    now = datetime.now(timezone.utc)
    name = x509.DNSName(host) if host.endswith(".local") else x509.IPAddress(ipaddress.ip_address(host))
    if cert.exists() and key.exists():
        existing = x509.load_pem_x509_certificate(cert.read_bytes())
        if (existing.not_valid_after_utc > now + timedelta(days=1)
                and name in existing.extensions.get_extension_for_class(x509.SubjectAlternativeName).value):
            return cert, key, existing.fingerprint(hashes.SHA256()).hex()
    private = ec.generate_private_key(ec.SECP256R1())
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "OneMotion")])
    leaf = (x509.CertificateBuilder().subject_name(subject).issuer_name(subject)
            .public_key(private.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now-timedelta(minutes=5)).not_valid_after(now+timedelta(days=365))
            .add_extension(x509.SubjectAlternativeName([name]), critical=False)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .sign(private, hashes.SHA256()))
    atomic_write(key, private.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                             serialization.NoEncryption()))
    atomic_write(cert, leaf.public_bytes(serialization.Encoding.PEM))
    return cert, key, leaf.fingerprint(hashes.SHA256()).hex()


class Listener(uvicorn.Server):
    def capture_signals(self):
        return nullcontext()  # The parent application owns process signals.


class SyncHost:
    def __init__(self, root, port=8443, external=None):
        self.root, self.port, self.external = root, port, external
        self.lock = asyncio.Lock()
        self.server = self.task = self.endpoint = None

    async def start(self):
        async with self.lock:
            if self.external:
                parts = urlsplit(self.external)
                if (parts.scheme != "https" or not parts.hostname or parts.path not in ("", "/")
                        or parts.username or parts.password or parts.query or parts.fragment):
                    raise HTTPException(503, "Invalid HTTPS origin")
                # Administrator-provided TLS reverse proxy runs phone_app separately.
                self.endpoint = {"url": self.external.rstrip("/")}
                return self.endpoint
            address = await asyncio.to_thread(local_address)
            if self.task and not self.task.done():
                if self.address == address:
                    return self.endpoint
                await self._stop()
            from .phone import phone_app
            host = await asyncio.to_thread(hostname, address)
            cert, key, pin = await asyncio.to_thread(identity, account.directory(self.root), host)
            sock = socket.socket()
            try:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                sock.bind((address, self.port))
                cfg = uvicorn.Config(phone_app(self.root), ssl_certfile=str(cert), ssl_keyfile=str(key),
                                     lifespan="off", access_log=False, log_config=None, ws="none",
                                     timeout_graceful_shutdown=4, limit_concurrency=12, proxy_headers=False)
                cfg.load()
                self.server = Listener(cfg)
                self.address = address
                self.task = asyncio.create_task(self.server.serve(sockets=[sock]))
                self.endpoint = {"url": f"https://{host}:{sock.getsockname()[1]}", "pin": pin}
                return self.endpoint
            except BaseException:
                sock.close()
                raise

    async def _stop(self):
        if self.task:
            self.server.should_exit = True
            await self.task
            self.task = self.server = None
        self.endpoint = None

    async def close(self):
        async with self.lock:
            await self._stop()

    async def maintain(self):
        while True:
            try:
                if account.read(self.root).get("enabled"):
                    await self.start()
            except (OSError, HTTPException):
                pass  # No Wi-Fi yet, or port busy. Web shows offline.
            await asyncio.sleep(30)

