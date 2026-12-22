#!/usr/bin/env python3
"""
Layer 2: Real LAN HTTPS Mobile Microphone End-to-End Verification Script.

Launches the real A3AcousticCalibrator binary in `--serve-lan-mic-selftest` mode
(running real NWListener + SelfSignedTLSIdentity) and verifies via real Python TLS sockets:
  1. Missing / invalid token rejected with HTTP 401 or 403 on /status, /api/state, and /api/audio.
  2. Valid token GET /status and GET /api/state return HTTP 200 with valid phase JSON.
  3. >= 1 MB (1,200,000 bytes = 300,000 Float32 samples) real PCM upload over TLS with exact
     sample-count and SHA-256 checksum match in both HTTP ACK and server-side receiveAudioBuffer.
  4. Mid-body abrupt disconnect + incomplete-header client timeout, followed by full recovery
     verified via fresh GET /status and post-recovery PCM upload checksum match.
"""

from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import math
import os
import select
import signal
import socket
import ssl
import struct
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path
from typing import Any


def make_unverified_tls_context() -> ssl.SSLContext:
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def build_realistic_pcm_float32(sample_count: int, sample_rate: float = 48_000.0) -> bytes:
    """Generates deterministic multi-tone acoustic Float32 LE PCM data."""
    buf = bytearray(sample_count * 4)
    two_pi = 2.0 * math.pi
    f1 = 55.0 / sample_rate
    f2 = 118.0 / sample_rate
    f3 = 1000.0 / sample_rate
    pack_into = struct.pack_into
    sin = math.sin
    for i in range(sample_count):
        v = 0.25 * sin(two_pi * f1 * i) + 0.15 * sin(two_pi * f2 * i) + 0.10 * sin(two_pi * f3 * i)
        pack_into("<f", buf, i * 4, v)
    return bytes(buf)


def https_request(
    host: str,
    port: int,
    method: str,
    path: str,
    body: bytes | None = None,
    headers: dict[str, str] | None = None,
    timeout: float = 15.0,
) -> tuple[int, str, bytes]:
    ctx = make_unverified_tls_context()
    conn = http.client.HTTPSConnection(host, port, timeout=timeout, context=ctx)
    try:
        req_headers = dict(headers or {})
        if body is not None:
            req_headers.setdefault("Content-Type", "application/octet-stream")
            req_headers["Content-Length"] = str(len(body))
        conn.request(method, path, body=body, headers=req_headers)
        resp = conn.getresponse()
        data = resp.read()
        return resp.status, resp.reason, data
    finally:
        conn.close()


def read_json_event(proc: subprocess.Popen[str], timeout_sec: float = 15.0) -> dict[str, Any]:
    assert proc.stdout is not None
    fd = proc.stdout.fileno()
    deadline = time.monotonic() + timeout_sec
    while time.monotonic() < deadline:
        remaining = max(0.05, deadline - time.monotonic())
        ready, _, _ = select.select([fd], [], [], remaining)
        if not ready:
            if proc.poll() is not None:
                raise RuntimeError(f"Server process exited prematurely with code {proc.returncode}")
            continue
        line = proc.stdout.readline()
        if not line:
            if proc.poll() is not None:
                raise RuntimeError(f"Server stdout closed prematurely (exit={proc.returncode})")
            continue
        line = line.strip()
        if not line:
            continue
        try:
            return json.loads(line)
        except json.JSONDecodeError:
            # Ignore stray OS/runtime log lines if any
            continue
    raise TimeoutError(f"Timed out after {timeout_sec}s waiting for server JSON event")


def run_verification(app_bin: Path) -> dict[str, Any]:
    t0 = time.monotonic()
    checks: list[dict[str, Any]] = []
    report: dict[str, Any] = {
        "layer": "Layer 2 - Real LAN HTTPS Mobile Mic E2E",
        "app_binary": str(app_bin),
        "status": "FAIL",
        "checks": checks,
    }

    if not app_bin.exists():
        report["error"] = f"App binary not found: {app_bin}"
        return report

    proc = subprocess.Popen(
        [str(app_bin), "--serve-lan-mic-selftest"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )

    try:
        # 0. Wait for live TLS listener ready event
        ready_ev = read_json_event(proc, timeout_sec=15.0)
        if ready_ev.get("event") != "ready":
            raise RuntimeError(f"Unexpected startup event from server: {ready_ev}")

        session_url = str(ready_ev["url"])
        token = str(ready_ev["token"])
        parsed = urllib.parse.urlparse(session_url)
        host = parsed.hostname or "127.0.0.1"
        port = parsed.port or 443
        report["session_url"] = session_url
        report["server_pid"] = ready_ev.get("pid")

        # 1. Invalid / missing token rejection (401/403)
        t_auth = time.monotonic()
        auth_probes = [
            ("GET", "/status", None),
            ("GET", "/status?t=invalid-token-999", None),
            ("GET", "/api/state?t=wrong-token-123", None),
            ("POST", "/api/audio?t=wrong-token-123&phase=recordingCenter&sr=48000", b"\x00\x00\x00\x00"),
        ]
        auth_results = []
        auth_ok = True
        for method, path, body in auth_probes:
            code, _, _ = https_request(host, port, method, path, body=body)
            auth_results.append({"method": method, "path": path, "http_status": code})
            if code not in (401, 403):
                auth_ok = False
        checks.append({
            "name": "invalid_token_rejection",
            "status": "PASS" if auth_ok else "FAIL",
            "elapsed_sec": round(time.monotonic() - t_auth, 3),
            "details": auth_results,
        })
        if not auth_ok:
            raise AssertionError(f"Unauthorized request was not rejected with 401/403: {auth_results}")

        # 2. Valid token GET /status & GET /api/state
        t_status = time.monotonic()
        st_code, _, st_body = https_request(host, port, "GET", f"/status?t={token}")
        st_json = json.loads(st_body.decode("utf-8"))
        api_code, _, api_body = https_request(host, port, "GET", f"/api/state?t={token}")
        api_json = json.loads(api_body.decode("utf-8"))
        status_ok = (
            st_code == 200
            and api_code == 200
            and "phase" in st_json
            and "sequence" in st_json
            and "durationSeconds" in st_json
        )
        checks.append({
            "name": "valid_token_status_endpoint",
            "status": "PASS" if status_ok else "FAIL",
            "elapsed_sec": round(time.monotonic() - t_status, 3),
            "status_http": st_code,
            "api_state_http": api_code,
            "payload": st_json,
        })
        if not status_ok:
            raise AssertionError(f"/status check failed: code={st_code}, body={st_json}")

        # 3. >= 1 MB real PCM upload over TLS + checksum & sample count verification
        t_upload = time.monotonic()
        sample_count = 300_000  # 300,000 * 4 bytes = 1,200,000 bytes (~1.14 MiB > 1 MB)
        pcm_bytes = build_realistic_pcm_float32(sample_count, sample_rate=48_000.0)
        assert len(pcm_bytes) >= 1_048_576, "Payload must be >= 1 MiB"
        expected_sha256 = hashlib.sha256(pcm_bytes).hexdigest()

        up_code, _, up_body = https_request(
            host,
            port,
            "POST",
            f"/api/audio?t={token}&phase=recordingCenter&sr=48000",
            body=pcm_bytes,
            timeout=30.0,
        )
        up_json = json.loads(up_body.decode("utf-8"))
        srv_recv = read_json_event(proc, timeout_sec=15.0)

        upload_ok = (
            up_code == 200
            and up_json.get("ok") is True
            and up_json.get("samples") == sample_count
            and up_json.get("sha256") == expected_sha256
            and srv_recv.get("event") == "received"
            and srv_recv.get("phase") == "recordingCenter"
            and srv_recv.get("samples") == sample_count
            and srv_recv.get("sha256") == expected_sha256
        )
        checks.append({
            "name": "pcm_upload_over_1mb_checksum",
            "status": "PASS" if upload_ok else "FAIL",
            "elapsed_sec": round(time.monotonic() - t_upload, 3),
            "payload_bytes": len(pcm_bytes),
            "sent_samples": sample_count,
            "expected_sha256": expected_sha256,
            "ack_http": up_code,
            "ack_samples": up_json.get("samples"),
            "ack_sha256": up_json.get("sha256"),
            "server_received_samples": srv_recv.get("samples"),
            "server_received_sha256": srv_recv.get("sha256"),
        })
        if not upload_ok:
            raise AssertionError(
                f"Large PCM upload verification failed: ack={up_json}, server={srv_recv}"
            )

        # 4. Abrupt mid-body disconnect & partial-header timeout -> recovery verification
        t_rec = time.monotonic()
        ctx = make_unverified_tls_context()

        # 4a. Mid-body abrupt disconnect (declares 512 KB, sends 1 KB, closes abruptly)
        raw_sock1 = socket.create_connection((host, port), timeout=5.0)
        tls_sock1 = ctx.wrap_socket(raw_sock1, server_hostname=host)
        partial_post = (
            f"POST /api/audio?t={token}&phase=verifyingB&sr=48000 HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            f"Content-Type: application/octet-stream\r\n"
            f"Content-Length: 524288\r\n\r\n"
        ).encode("utf-8") + (b"\x01\x02\x03\x04" * 256)
        tls_sock1.sendall(partial_post)
        tls_sock1.close()

        # 4b. Incomplete HTTP header + client read timeout
        raw_sock2 = socket.create_connection((host, port), timeout=5.0)
        tls_sock2 = ctx.wrap_socket(raw_sock2, server_hostname=host)
        tls_sock2.settimeout(0.35)
        tls_sock2.sendall(f"GET /status?t={token} HTTP/1.1\r\nHost: {host}".encode("utf-8"))
        timed_out_as_expected = False
        try:
            _ = tls_sock2.recv(1024)
        except (TimeoutError, socket.timeout, ssl.SSLError, OSError):
            timed_out_as_expected = True
        finally:
            tls_sock2.close()

        time.sleep(0.4)
        if proc.poll() is not None:
            raise RuntimeError(f"Server crashed after disconnect/timeout stress (exit={proc.returncode})")

        # 4c. Post-disconnect recovery: fresh /status + fresh PCM upload
        rec_st_code = 0
        last_status_exc: Exception | None = None
        for attempt in range(3):
            try:
                rec_st_code, _, _ = https_request(host, port, "GET", f"/status?t={token}")
                last_status_exc = None
                break
            except (http.client.RemoteDisconnected, ConnectionResetError) as exc:
                last_status_exc = exc
                if attempt < 2:
                    time.sleep(0.25)
        if last_status_exc is not None:
            raise last_status_exc
        rec_samples = 16_384  # 65,536 bytes
        rec_pcm = build_realistic_pcm_float32(rec_samples, sample_rate=48_000.0)
        rec_sha256 = hashlib.sha256(rec_pcm).hexdigest()
        rec_up_code, _, rec_up_body = https_request(
            host,
            port,
            "POST",
            f"/api/audio?t={token}&phase=verifyingB&sr=48000",
            body=rec_pcm,
            timeout=15.0,
        )
        rec_up_json = json.loads(rec_up_body.decode("utf-8"))
        rec_srv_ev = read_json_event(proc, timeout_sec=15.0)

        recovery_ok = (
            timed_out_as_expected
            and rec_st_code == 200
            and rec_up_code == 200
            and rec_up_json.get("samples") == rec_samples
            and rec_up_json.get("sha256") == rec_sha256
            and rec_srv_ev.get("event") == "received"
            and rec_srv_ev.get("phase") == "verifyingB"
            and rec_srv_ev.get("samples") == rec_samples
            and rec_srv_ev.get("sha256") == rec_sha256
        )
        checks.append({
            "name": "disconnect_and_timeout_recovery",
            "status": "PASS" if recovery_ok else "FAIL",
            "elapsed_sec": round(time.monotonic() - t_rec, 3),
            "client_timeout_observed": timed_out_as_expected,
            "post_recovery_status_http": rec_st_code,
            "post_recovery_upload_http": rec_up_code,
            "post_recovery_samples": rec_srv_ev.get("samples"),
            "post_recovery_sha256_match": rec_srv_ev.get("sha256") == rec_sha256,
        })
        if not recovery_ok:
            raise AssertionError(
                f"Recovery after disconnect/timeout failed: status={rec_st_code}, ack={rec_up_json}, server={rec_srv_ev}"
            )

        report["status"] = "PASS"
    except Exception as exc:
        report["status"] = "FAIL"
        report["error"] = f"{type(exc).__name__}: {exc}"
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
            try:
                proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=3.0)
        report["elapsed_sec"] = round(time.monotonic() - t0, 3)

    return report


def main() -> int:
    parser = argparse.ArgumentParser(description="Layer 2: Real LAN HTTPS Mobile Mic E2E Verification")
    parser.add_argument(
        "--app-bin",
        default="dist/A3AcousticCalibrator.app/Contents/MacOS/A3AcousticCalibrator",
        help="Path to the A3AcousticCalibrator executable",
    )
    parser.add_argument(
        "--report-json",
        default=None,
        help="Optional output path to write JSON report",
    )
    args = parser.parse_args()

    result = run_verification(Path(args.app_bin).resolve())
    serialized = json.dumps(result, ensure_ascii=False, indent=2)
    if args.report_json:
        out_path = Path(args.report_json)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(serialized + "\n", encoding="utf-8")
    print(serialized)
    return 0 if result["status"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
