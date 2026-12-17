"""Advertise the server on the LAN via Bonjour so the app can discover it."""

import logging
import socket

log = logging.getLogger(__name__)

SERVICE_TYPE = "_limitlesser._tcp.local."


def _lan_ip() -> str:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.0.2.1", 80))  # no traffic sent; just picks the LAN interface
        return s.getsockname()[0]
    finally:
        s.close()


class BonjourAdvertiser:
    def __init__(self, port: int):
        self.port = port
        self._zc = None
        self._info = None

    def start(self) -> None:
        try:
            from zeroconf import ServiceInfo, Zeroconf

            hostname = socket.gethostname().split(".")[0]
            self._info = ServiceInfo(
                SERVICE_TYPE,
                f"Limitlesser on {hostname}.{SERVICE_TYPE}",
                addresses=[socket.inet_aton(_lan_ip())],
                port=self.port,
                properties={"path": "/v1"},
                server=f"{hostname}.local.",
            )
            self._zc = Zeroconf()
            self._zc.register_service(self._info)
            log.info("bonjour: advertising %s on port %d", SERVICE_TYPE, self.port)
        except Exception:  # noqa: BLE001 — mDNS failure must not break the server
            log.exception("bonjour advertising failed (server still reachable by IP)")

    def stop(self) -> None:
        if self._zc is not None:
            try:
                self._zc.unregister_service(self._info)
                self._zc.close()
            except Exception:  # noqa: BLE001
                log.exception("bonjour shutdown failed")
            self._zc = None
