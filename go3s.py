#!/usr/bin/env python3
"""360go - importa fotos e videos da Insta360 GO 3S para o Mac por Wi-Fi.

Sem dependencias: so a biblioteca padrao do Python 3.8+.

Antes de usar:
  1. Ligue o Action Pod com a camera dentro (tela normal, sem cabo USB).
  2. Conecte o Mac na rede Wi-Fi da camera ("GO 3S xxxxxx.OSC").
     A senha esta no Pod, em Ajustes > Wi-Fi.

Comandos:
  python3 go3s.py status              # testa conexao e autorizacao
  python3 go3s.py ls                  # lista o que esta na camera
  python3 go3s.py ls --dia 2026-11-28
  python3 go3s.py baixar              # baixa o que ainda nao esta no Mac
  python3 go3s.py baixar --dia 2026-11-28
  python3 go3s.py baixar -o ~/Movies/GO3S --lrv

Protocolo (TCP 6666 + HTTP 80) baseado nos projetos abertos
insta360-go-ultra-transfer (MIT, Vitalii Elenhaupt) e
insta360-go3s-mac-import (MIT), validado no firmware v1.3.59.
Se a camera parar de responder, reinicie camera e Pod (botao por 7 s).
"""

import argparse
import http.client
import os
import re
import socket
import struct
import sys
import threading
import time
import uuid

HOST = os.environ.get("GO3S_IP", "192.168.42.1")
PORT = int(os.environ.get("GO3S_TCP_PORT", "6666"))
HTTP_PORT = int(os.environ.get("GO3S_HTTP_PORT", "80"))
HERE = os.path.dirname(os.path.abspath(__file__))
ID_FILE = os.path.join(HERE, ".360go-id")
DEFAULT_DEST = os.path.expanduser("~/Movies/GO3S")

PKT_SYNC = b"\x06\x00\x00syNceNdinS"
PKT_KEEPALIVE = b"\x05\x00\x00"
TYPE_COMMAND = b"\x04\x00\x00"
CMD_GET_FILE_LIST = 13
CMD_CHECK_AUTHORIZATION = 39
CMD_REQUEST_AUTHORIZATION = 86
NOTIFY_AUTHORIZATION_RESULT = 8209
STAMP = re.compile(r"(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})")


class CameraError(Exception):
    pass


# ---------------------------------------------------------------- protobuf minimo
def varint(value):
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def f_varint(field, value):
    return varint(field << 3) + varint(value)


def f_bytes(field, data):
    return varint(field << 3 | 2) + varint(len(data)) + data


def decode_fields(body):
    fields, i, n = [], 0, len(body)

    def read_varint(pos):
        value, shift = 0, 0
        while pos < n:
            b = body[pos]
            pos += 1
            value |= (b & 0x7F) << shift
            shift += 7
            if not b & 0x80:
                break
        return value, pos

    while i < n:
        tag, i = read_varint(i)
        field, wire = tag >> 3, tag & 7
        if wire == 0:
            value, i = read_varint(i)
            fields.append((field, wire, value))
        elif wire == 2:
            length, i = read_varint(i)
            fields.append((field, wire, body[i:i + length]))
            i += length
        elif wire == 1:
            i += 8
        elif wire == 5:
            i += 4
        else:
            break
    return fields


# ---------------------------------------------------------------- sessao 6666
class Camera:
    """Sessao de controle. O HTTP da camera so responde com ela aberta."""

    def __init__(self):
        self.sock = None
        self.closed = threading.Event()
        self.synced = threading.Event()
        self.send_lock = threading.Lock()
        self.pending = {}
        self.pending_lock = threading.Lock()
        self.seq = 0
        self.auth_event = threading.Event()
        self.auth_body = b""
        self.error = None

    def connect(self):
        try:
            sock = socket.create_connection((HOST, PORT), timeout=5)
        except OSError as exc:
            raise CameraError(
                "Nao alcancei a camera (%s). O Mac esta na rede 'GO 3S ....OSC'?" % exc)
        sock.settimeout(None)
        self.sock = sock
        threading.Thread(target=self._reader, daemon=True).start()
        self._send(PKT_SYNC)
        if not self.synced.wait(6):
            self._send(PKT_KEEPALIVE)
            self._send(PKT_SYNC)
            if not self.synced.wait(4):
                self.close()
                raise CameraError(
                    "A camera aceitou a conexao mas nao respondeu. Tire o cabo USB, "
                    "feche o app do iPhone e reinicie camera e Pod (botao por 7 s).")
        threading.Thread(target=self._keepalive, daemon=True).start()

    def close(self):
        self.closed.set()
        if self.sock:
            try:
                self.sock.close()
            except OSError:
                pass

    def alive(self):
        return self.error is None and not self.closed.is_set()

    def _send(self, payload):
        with self.send_lock:
            self.sock.sendall(struct.pack("<I", len(payload) + 4) + payload)

    def _keepalive(self):
        while not self.closed.wait(2.0):
            try:
                self._send(PKT_KEEPALIVE)
            except OSError as exc:
                self.error = "keepalive: %s" % exc
                return

    def _reader(self):
        buf = b""
        while not self.closed.is_set():
            try:
                chunk = self.sock.recv(65536)
            except OSError as exc:
                if not self.closed.is_set():
                    self.error = "recv: %s" % exc
                return
            if not chunk:
                if not self.closed.is_set():
                    self.error = "a camera fechou a sessao"
                return
            buf += chunk
            while len(buf) >= 4:
                length = struct.unpack("<I", buf[:4])[0]
                if length < 4 or length > 32 * 1024 * 1024:
                    buf = buf[1:]
                    continue
                if len(buf) < length:
                    break
                self._handle(buf[4:length])
                buf = buf[length:]

    def _handle(self, pkt):
        if pkt == PKT_SYNC or b"syNceNdinS" in pkt[:16]:
            self.synced.set()
            return
        if pkt[:3] != TYPE_COMMAND or len(pkt) < 12:
            return
        code = struct.unpack("<H", pkt[3:5])[0]
        seq = int.from_bytes(pkt[6:9], "little")
        body = pkt[12:]
        with self.pending_lock:
            waiter = self.pending.pop(seq, None)
        if waiter:
            waiter[1].append((code, body))
            waiter[0].set()
        elif code == NOTIFY_AUTHORIZATION_RESULT:
            self.auth_body = body
            self.auth_event.set()

    def command(self, cmd, proto=b"", timeout=8.0):
        evt, slot = threading.Event(), []
        with self.pending_lock:
            self.seq += 1
            seq = self.seq
            self.pending[seq] = (evt, slot)
        self._send(TYPE_COMMAND + struct.pack("<H", cmd) + b"\x02"
                   + struct.pack("<I", seq)[:3] + b"\x80\x00\x00" + proto)
        if not evt.wait(timeout):
            with self.pending_lock:
                self.pending.pop(seq, None)
            return None, b""
        return slot[0]

    def list_files(self):
        uris, total, start = [], None, 0
        while True:
            body = f_varint(1, 2) + f_varint(2, start) + f_varint(3, 100)
            code, resp = self.command(CMD_GET_FILE_LIST, body, timeout=25)
            if code != 200:
                raise CameraError("A camera nao devolveu a lista (codigo %s)." % code)
            page = []
            for field, wire, value in decode_fields(resp):
                if field == 1 and wire == 2:
                    page.append(value.decode("utf-8", "replace"))
                elif field == 2 and wire == 0:
                    total = value
            uris.extend(page)
            start += len(page)
            if not page or (total is not None and start >= total):
                return uris

    def auth_status(self, ident):
        code, body = self.command(CMD_CHECK_AUTHORIZATION, f_bytes(1, ident.encode()), timeout=6)
        if code != 200:
            return None
        for field, wire, value in decode_fields(body):
            if field == 1 and wire == 0:
                return value
        return 0

    def ensure_authorized(self):
        ident = client_id()
        status = self.auth_status(ident)
        if status == 0:
            return
        self.auth_event.clear()
        self.command(CMD_REQUEST_AUTHORIZATION, b"", timeout=6)
        print(">>> Confirme na tela do Action Pod para autorizar este Mac (espero 45 s)...")
        self.auth_event.wait(45)
        if self.auth_status(ident) != 0:
            raise CameraError("A camera nao autorizou este Mac. Rode de novo e confirme no Pod.")
        print("Mac autorizado.")


def client_id():
    if os.path.exists(ID_FILE):
        with open(ID_FILE) as fh:
            value = fh.read().strip()
        if value:
            return value
    value = str(uuid.uuid4()).upper()
    with open(ID_FILE, "w") as fh:
        fh.write(value)
    return value


# ---------------------------------------------------------------- arquivos
class Entry:
    def __init__(self, uri):
        self.uri = uri
        self.name = uri.rstrip("/").rsplit("/", 1)[-1]
        low = self.name.lower()
        self.is_lrv = low.endswith(".lrv")
        self.kind = "video" if low.endswith(".mp4") else ("previa" if self.is_lrv else "foto")
        m = STAMP.search(self.name)
        self.day = "%s-%s-%s" % (m.group(1), m.group(2), m.group(3)) if m else "sem-data"
        self.clock = "%s:%s:%s" % (m.group(4), m.group(5), m.group(6)) if m else ""
        self.epoch = None
        if m:
            try:
                self.epoch = time.mktime(tuple(int(g) for g in m.groups()) + (0, 0, -1))
            except (ValueError, OverflowError):
                self.epoch = None


def select(entries, day=None, include_lrv=False):
    out = [e for e in entries if include_lrv or not e.is_lrv]
    if day:
        out = [e for e in out if e.day == day]
    return out


def human(n):
    if n is None:
        return "?"
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1000 or unit == "GB":
            return ("%d %s" % (n, unit)) if unit == "B" else ("%.1f %s" % (n, unit))
        n /= 1000.0


def remote_size(uri):
    conn = http.client.HTTPConnection(HOST, HTTP_PORT, timeout=15)
    try:
        conn.request("GET", uri, headers={"Range": "bytes=0-0"})
        resp = conn.getresponse()
        resp.read()
        rng = resp.getheader("Content-Range", "")
        if "/" in rng:
            return int(rng.rsplit("/", 1)[1])
        length = resp.getheader("Content-Length")
        return int(length) if (resp.status == 200 and length) else None
    finally:
        conn.close()


def download(cam, entry, dest_dir, index, total_files):
    """Baixa um arquivo com retomada. Devolve (estado, bytes)."""
    final = os.path.join(dest_dir, entry.name)
    part = final + ".part"
    size = remote_size(entry.uri)
    prefix = "[%d/%d] %s" % (index, total_files, entry.name)
    if size is not None and os.path.exists(final) and os.path.getsize(final) == size:
        print("%s  ja existe (%s)" % (prefix, human(size)))
        return "existe", 0

    start = os.path.getsize(part) if os.path.exists(part) else 0
    if size is not None and start > size:
        start = 0
    conn = http.client.HTTPConnection(HOST, HTTP_PORT, timeout=30)
    began = time.monotonic()
    got = 0
    try:
        headers = {"Range": "bytes=%d-" % start} if start else {}
        conn.request("GET", entry.uri, headers=headers)
        resp = conn.getresponse()
        if resp.status not in (200, 206):
            raise CameraError("HTTP %s ao baixar %s" % (resp.status, entry.name))
        if resp.status == 200:
            start = 0
        mode = "ab" if start else "wb"
        last = 0.0
        with open(part, mode) as fh:
            while True:
                chunk = resp.read(512 * 1024)
                if not chunk:
                    break
                fh.write(chunk)
                got += len(chunk)
                now = time.monotonic()
                if now - last > 0.5:
                    last = now
                    done = start + got
                    pct = (" %3d%%" % (100 * done // size)) if size else ""
                    speed = got / max(now - began, 0.001) / 1e6
                    sys.stdout.write("\r%s %s%s  %.1f MB/s   " % (prefix, human(done), pct, speed))
                    sys.stdout.flush()
                if not cam.alive():
                    raise CameraError("A sessao com a camera caiu (%s)." % cam.error)
    finally:
        conn.close()

    written = os.path.getsize(part)
    if size is not None and written != size:
        raise CameraError("%s veio incompleto (%s de %s). Rode de novo para retomar."
                          % (entry.name, human(written), human(size)))
    os.replace(part, final)
    if entry.epoch:
        os.utime(final, (entry.epoch, entry.epoch))
    secs = max(time.monotonic() - began, 0.001)
    sys.stdout.write("\r%s  %s em %.1fs (%.1f MB/s)        \n"
                     % (prefix, human(written), secs, got / secs / 1e6))
    return "baixado", got


# ---------------------------------------------------------------- comandos
def open_camera():
    cam = Camera()
    cam.connect()
    cam.ensure_authorized()
    return cam


def cmd_status(_args):
    cam = open_camera()
    try:
        entries = [Entry(u) for u in cam.list_files()]
        videos = sum(1 for e in entries if e.kind == "video")
        fotos = sum(1 for e in entries if e.kind == "foto")
        print("Camera conectada e Mac autorizado.")
        print("Na camera: %d videos, %d fotos (%d arquivos no total)." % (videos, fotos, len(entries)))
        probe = next((e for e in entries if not e.is_lrv), None)
        if probe:
            size = remote_size(probe.uri)
            print("Servidor de arquivos: %s" % ("OK" if size else "sem resposta"))
    finally:
        cam.close()
    return 0


def cmd_ls(args):
    cam = open_camera()
    try:
        entries = select([Entry(u) for u in cam.list_files()], args.dia, args.lrv)
    finally:
        cam.close()
    current = None
    for e in entries:
        if e.day != current:
            current = e.day
            print("\n%s" % current)
        print("  %s  %-6s %s" % (e.clock, e.kind, e.name))
    print("\n%d arquivos." % len(entries))
    return 0


def cmd_baixar(args):
    dest = os.path.abspath(os.path.expanduser(args.saida))
    os.makedirs(dest, exist_ok=True)
    cam = open_camera()
    baixados = existentes = 0
    total_bytes = 0
    began = time.monotonic()
    try:
        entries = select([Entry(u) for u in cam.list_files()], args.dia, args.lrv)
        if not entries:
            print("Nada para baixar com esse filtro.")
            return 0
        print("Destino: %s" % dest)
        for i, entry in enumerate(entries, 1):
            state, got = download(cam, entry, dest, i, len(entries))
            if state == "baixado":
                baixados += 1
                total_bytes += got
            else:
                existentes += 1
    except KeyboardInterrupt:
        print("\nInterrompido. Rode de novo para continuar de onde parou.")
        return 130
    finally:
        cam.close()
    secs = max(time.monotonic() - began, 0.001)
    print("\nPronto: %d baixados (%s em %.0fs), %d ja estavam no Mac."
          % (baixados, human(total_bytes), secs, existentes))
    return 0


def main():
    parser = argparse.ArgumentParser(description="Importa midia da Insta360 GO 3S por Wi-Fi.")
    sub = parser.add_subparsers(dest="cmd")
    sub.add_parser("status", help="testa conexao, autorizacao e servidor de arquivos")
    p_ls = sub.add_parser("ls", help="lista os arquivos da camera")
    p_ls.add_argument("--dia", help="so um dia, no formato AAAA-MM-DD")
    p_ls.add_argument("--lrv", action="store_true", help="inclui as previas .lrv")
    p_dl = sub.add_parser("baixar", help="baixa o que ainda nao esta no Mac")
    p_dl.add_argument("--dia", help="so um dia, no formato AAAA-MM-DD")
    p_dl.add_argument("--lrv", action="store_true", help="inclui as previas .lrv")
    p_dl.add_argument("-o", "--saida", default=DEFAULT_DEST,
                      help="pasta de destino (padrao: ~/Movies/GO3S)")
    args = parser.parse_args()
    if not args.cmd:
        parser.print_help()
        return 1
    try:
        return {"status": cmd_status, "ls": cmd_ls, "baixar": cmd_baixar}[args.cmd](args)
    except CameraError as exc:
        print("ERRO: %s" % exc)
        return 1
    except (OSError, http.client.HTTPException) as exc:
        print("ERRO de rede: %r. A camera ainda esta ligada e o Mac na rede dela?" % exc)
        return 1


if __name__ == "__main__":
    sys.exit(main())
