#!/usr/bin/env python3
"""Prints the RSA private key of an OpenPGP secret key as PEM (PKCS #1).

FreeBSD's `pkg repo` signs repositories with a PEM RSA key; this lets it use
the same key as the apt and dnf repositories. The key must be an unprotected
v4 RSA key, as gpg exports one that has no passphrase.

    gpg --export-secret-keys KEY | scripts/pgp-rsa-key.py > key.pem
"""
import base64
import sys


def packets(data):
    """Yields (tag, body) for each OpenPGP packet."""
    i = 0
    while i < len(data):
        b = data[i]
        if not b & 0x80:
            raise ValueError("not an OpenPGP packet")
        if b & 0x40:  # new format
            tag = b & 0x3F
            o = data[i + 1]
            if o < 192:
                n, i = o, i + 2
            elif o < 224:
                n, i = ((o - 192) << 8) + data[i + 2] + 192, i + 3
            elif o == 255:
                n, i = int.from_bytes(data[i + 2 : i + 6], "big"), i + 6
            else:
                raise ValueError("partial body lengths are not supported")
        else:  # old format
            tag = (b >> 2) & 0x0F
            size = {0: 1, 1: 2, 2: 4}.get(b & 3)
            if size is None:
                raise ValueError("indeterminate packet length")
            n = int.from_bytes(data[i + 1 : i + 1 + size], "big")
            i += 1 + size
        yield tag, data[i : i + n]
        i += n


def mpis(body, i, count):
    out = []
    for _ in range(count):
        bits = int.from_bytes(body[i : i + 2], "big")
        n = (bits + 7) // 8
        out.append(int.from_bytes(body[i + 2 : i + 2 + n], "big"))
        i += 2 + n
    return out, i


def der_int(v):
    b = v.to_bytes(v.bit_length() // 8 + 1, "big")  # leading zero keeps it positive
    return b"\x02" + der_len(len(b)) + b


def der_len(n):
    if n < 128:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def main():
    data = sys.stdin.buffer.read()
    if data.lstrip().startswith(b"-----BEGIN PGP"):
        lines = data.decode().strip().splitlines()
        body = lines[lines.index("") + 1 :]
        data = base64.b64decode("".join(l for l in body if not l.startswith(("=", "-----"))))
    for tag, body in packets(data):
        if tag != 5:  # secret key
            continue
        if body[0] != 4:
            sys.exit(f"secret key packet version {body[0]}, not 4")
        if body[5] not in (1, 2, 3):
            sys.exit(f"public key algorithm {body[5]}, not RSA")
        (n, e), i = mpis(body, 6, 2)
        if body[i] != 0:
            sys.exit("the secret key is protected with a passphrase")
        (d, p, q, _), _ = mpis(body, i + 1, 4)
        if p * q != n or pow(pow(2, e, n), d, n) != 2:
            sys.exit("inconsistent RSA key")
        fields = [0, n, e, d, p, q, d % (p - 1), d % (q - 1), pow(q, -1, p)]
        seq = b"".join(der_int(v) for v in fields)
        der = b"\x30" + der_len(len(seq)) + seq
        b64 = base64.b64encode(der).decode()
        print("-----BEGIN RSA PRIVATE KEY-----")
        for k in range(0, len(b64), 64):
            print(b64[k : k + 64])
        print("-----END RSA PRIVATE KEY-----")
        return
    sys.exit("no secret key in the input")


if __name__ == "__main__":
    main()
