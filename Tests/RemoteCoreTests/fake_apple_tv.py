"""A simulated Apple TV: pairs with PIN 1234, then prints each command it receives as a JSON line.

Needs the `cryptography` package. With --advertise NAME ID it also shows up in the app on this Mac.
"""
import hashlib, json, os, socketserver, struct, subprocess, sys, threading, uuid

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

PIN = "1234"
DEVICE_ID = str(uuid.uuid4()).encode()
SIGN = Ed25519PrivateKey.generate()
SIGN_PUB = SIGN.public_key().public_bytes_raw()
PAIRED = {}
STATE = {"volume": 0.5, "awake": True}
# 2^3072 - 2^3008 - 1 + 2^64 * (floor(2^2942 * pi) + 1690314)


def _pi(bits):
    def atan_inv(x):
        term = total = (1 << bits) // x
        n, sign = 3, -1
        while term:
            term //= x * x
            total += sign * (term // n)
            n, sign = n + 2, -sign
        return total
    return 4 * (4 * atan_inv(5) - atan_inv(239))


N = 2**3072 - 2**3008 - 1 + 2**64 * ((_pi(3300) >> (3300 - 2942)) + 1690314)
G = 5


def log(**event):
    print(json.dumps(event), flush=True)


def sha(*parts):
    return hashlib.sha512(b"".join(parts)).digest()


def num(b):
    return int.from_bytes(b, "big")


def pad(n):
    return n.to_bytes(384, "big")


def hkdf(secret, salt, info):
    return HKDF(hashes.SHA512(), 32, salt.encode(), info.encode()).derive(secret)


def label(name):
    return b"\0" * 4 + name.encode()


def tlv(*items):
    out = b""
    for tag, value in items:
        for i in range(0, max(len(value), 1), 255):
            chunk = value[i:i + 255]
            out += bytes([tag, len(chunk)]) + chunk
    return out


def untlv(data):
    out, i = {}, 0
    while i < len(data):
        out[data[i]] = out.get(data[i], b"") + data[i + 2:i + 2 + data[i + 1]]
        i += 2 + data[i + 1]
    return out


def pack(v, seen=None):
    """Like a real device, replaces repeated values with back references."""
    seen = [] if seen is None else seen
    if isinstance(v, dict):
        return bytes([0xE0 + min(len(v), 15)]) + b"".join(pack(k, seen) + pack(x, seen) for k, x in v.items()) + (b"\3" if len(v) > 14 else b"")
    if isinstance(v, list):
        return bytes([0xD0 + min(len(v), 15)]) + b"".join(pack(x, seen) for x in v) + (b"\3" if len(v) > 14 else b"")
    if isinstance(v, bool):
        return b"\1" if v else b"\2"
    if isinstance(v, int):
        out = bytes([v + 8]) if v < 40 else b"\x33" + struct.pack("<Q", v)
    elif isinstance(v, float):
        out = b"\x36" + struct.pack("<d", v)
    elif isinstance(v, str):
        out = bytes([0x40 + len(v.encode())]) + v.encode()
    else:
        out = bytes([0x70 + len(v)]) + v if len(v) <= 32 else b"\x92" + struct.pack("<H", len(v)) + v
    if len(out) > 1:
        if out in seen:
            return bytes([0xA0 + seen.index(out)])
        seen.append(out)
    return out


def unpack(data):
    pos = 0

    def take(n):
        nonlocal pos
        assert pos + n <= len(data)
        pos += n
        return data[pos - n:pos]

    def little(n):
        return int.from_bytes(take(n), "little")

    def items(n, read):
        nonlocal pos
        out = []
        while (data[pos] != 3) if n == 15 else (len(out) < n):
            out.append(read())
        if n == 15:
            pos += 1
        return out

    def value():
        t = take(1)[0]
        if t in (1, 2): return t == 1
        if t == 4: return None
        if 8 <= t <= 0x2F: return t - 8
        if 0x30 <= t <= 0x33: return little(1 << (t - 0x30))
        if t == 0x36: return struct.unpack("<d", take(8))[0]
        if 0x40 <= t <= 0x60: return take(t - 0x40).decode()
        if 0x61 <= t <= 0x64: return take(little(t - 0x60)).decode()
        if 0x70 <= t <= 0x90: return take(t - 0x70)
        if 0x91 <= t <= 0x94: return take(little(1 << (t - 0x91)))
        if 0xD0 <= t <= 0xDF: return items(t & 15, value)
        if 0xE0 <= t <= 0xEF: return dict(items(t & 15, lambda: (value(), value())))
        raise ValueError(hex(t))

    out = value()
    assert pos == len(data), "trailing bytes"
    return out


class Handler(socketserver.BaseRequestHandler):
    keys = None

    def read(self, n):
        out = b""
        while len(out) < n:
            chunk = self.request.recv(n - len(out))
            if not chunk:
                raise ConnectionError
            out += chunk
        return out

    def send(self, frame, message):
        data = pack(message)
        header = bytes([frame]) + (len(data) + (16 if self.keys else 0)).to_bytes(3, "big")
        if self.keys:
            data = self.keys[1].encrypt(self.tx.to_bytes(12, "little"), data, header)
            self.tx += 1
        self.request.sendall(header + data)

    def handle(self):
        self.rx = self.tx = 0
        try:
            while True:
                header = self.read(4)
                data = self.read(num(header[1:]))
                if self.keys:
                    data = self.keys[0].decrypt(self.rx.to_bytes(12, "little"), data, header)
                    self.rx += 1
                message = unpack(data)
                if header[0] in (3, 4):
                    self.pair_setup(untlv(message["_pd"]))
                elif header[0] in (5, 6):
                    self.pair_verify(untlv(message["_pd"]))
                else:
                    assert self.keys, "command before authentication"
                    self.command(message)
        except ConnectionError:
            log(event="disconnected")

    def pair_setup(self, m):
        step = m[6][0]
        if step == 1:
            self.salt = b"\x01" + os.urandom(15)
            self.v = pow(G, num(sha(self.salt, sha(f"Pair-Setup:{PIN}".encode()))), N)
            self.b = num(os.urandom(32))
            k = num(sha(pad(N), pad(G)))
            self.B = pad((k * self.v + pow(G, self.b, N)) % N)
            log(event="show_pin", pin=PIN)
            self.send(4, {"_pd": tlv((6, b"\2"), (2, self.salt), (3, self.B), (27, b"\1")), "_pwTy": 1})
        elif step == 3:
            A = m[3]
            S = pow(num(A) * pow(self.v, num(sha(pad(num(A)), self.B)), N), self.b, N)
            self.K = sha(S.to_bytes((S.bit_length() + 7) // 8, "big"))
            group = bytes(x ^ y for x, y in zip(sha(pad(N)), sha(b"\5")))
            if m[4] != sha(group, sha(b"Pair-Setup"), self.salt, A, self.B, self.K):
                log(event="wrong_pin")
                return self.send(4, {"_pd": tlv((6, b"\4"), (7, b"\2"))})
            self.send(4, {"_pd": tlv((6, b"\4"), (4, sha(A, m[4], self.K)))})
        elif step == 5:
            box = ChaCha20Poly1305(hkdf(self.K, "Pair-Setup-Encrypt-Salt", "Pair-Setup-Encrypt-Info"))
            c = untlv(box.decrypt(label("PS-Msg05"), m[5], None))
            signed = hkdf(self.K, "Pair-Setup-Controller-Sign-Salt", "Pair-Setup-Controller-Sign-Info") + c[1] + c[3]
            Ed25519PublicKey.from_public_bytes(c[3]).verify(c[10], signed)
            PAIRED[c[1]] = c[3]
            log(event="paired", name=unpack(c[17])["name"])
            x = hkdf(self.K, "Pair-Setup-Accessory-Sign-Salt", "Pair-Setup-Accessory-Sign-Info")
            reply = tlv((1, DEVICE_ID), (3, SIGN_PUB), (10, SIGN.sign(x + DEVICE_ID + SIGN_PUB)),
                        (17, pack({"name": "Living Room", "model": "AppleTV14,1"})))
            self.send(4, {"_pd": tlv((6, b"\6"), (5, box.encrypt(label("PS-Msg06"), reply, None)))})

    def pair_verify(self, m):
        if m[6][0] == 1:
            private = X25519PrivateKey.generate()
            self.ours, self.theirs = private.public_key().public_bytes_raw(), m[3]
            self.shared = private.exchange(X25519PublicKey.from_public_bytes(self.theirs))
            self.box = ChaCha20Poly1305(hkdf(self.shared, "Pair-Verify-Encrypt-Salt", "Pair-Verify-Encrypt-Info"))
            reply = tlv((1, DEVICE_ID), (10, SIGN.sign(self.ours + DEVICE_ID + self.theirs)))
            self.send(6, {"_pd": tlv((6, b"\2"), (3, self.ours), (5, self.box.encrypt(label("PV-Msg02"), reply, None)))})
        else:
            c = untlv(self.box.decrypt(label("PV-Msg03"), m[5], None))
            if c[1] not in PAIRED:
                return self.send(6, {"_pd": tlv((6, b"\4"), (7, b"\2"))})
            Ed25519PublicKey.from_public_bytes(PAIRED[c[1]]).verify(c[10], self.theirs + c[1] + self.ours)
            self.send(6, {"_pd": tlv((6, b"\4"))})
            self.keys = [ChaCha20Poly1305(hkdf(self.shared, "", i)) for i in ("ClientEncrypt-main", "ServerEncrypt-main")]
            # Sent back to back with the reply above to catch clients that switch to encryption late.
            self.event("SystemStatus", {"state": 3})

    def event(self, name, content):
        self.send(8, {"_i": name, "_x": 1234, "_t": 1, "_c": content})

    def command(self, m):
        name, content, reply = m["_i"], m["_c"], {}
        log(event=name, **{k: v if not isinstance(v, bytes) else v.decode() for k, v in content.items()})
        if m["_t"] == 1:
            if "_iMC" in content.get("_regEvents", []):
                self.event("_iMC", {"_mcF": 0x0100})
            return
        if name == "_sessionStart":
            reply = {"_sid": 5555}
        elif name == "FetchAttentionState":
            reply = {"state": 3 if STATE["awake"] else 1}
        elif name == "_mcc" and content["_mcc"] == 5:
            reply = {"_vol": STATE["volume"]}
        elif name == "_mcc" and content["_mcc"] == 6:
            STATE["volume"] = content["_vol"]
        elif name == "_hidC" and content["_hidC"] in (12, 13):
            STATE["awake"] = content["_hidC"] == 13
            self.event("SystemStatus", {"state": 3 if STATE["awake"] else 1})
        self.send(8, {"_i": name, "_x": m["_x"], "_t": 3, "_c": reply})


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


if __name__ == "__main__":
    server = Server(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    log(event="listening", port=port)
    if "--advertise" in sys.argv:
        name, identifier = sys.argv[sys.argv.index("--advertise") + 1:][:2]
        advert = subprocess.Popen(["dns-sd", "-i", "lo0", "-R", name, "_companion-link._tcp", "local", str(port),
                                   "rpMd=AppleTV14,1", "rpMRtID=" + identifier], stdout=subprocess.DEVNULL)
        import atexit, signal
        atexit.register(advert.terminate)
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    else:
        # Exit along with the test process that started us.
        threading.Thread(target=lambda: (sys.stdin.read(), os._exit(0)), daemon=True).start()
    server.serve_forever()
