#!/usr/bin/env python3
"""QUIC v1 client Initial for VT-32 ④ (detailed design 9.9): one datagram of
1200 bytes whose CRYPTO frame carries a whole TLS 1.3 ClientHello, with the
packet and header protection of RFC 9001 section 5.

OpenSSL writes the ClientHello into a memory BIO, as in tests/guest/hello.py,
with the server name NAME, ALPN h3 and only an x25519 key share, so that the
message fits one Initial; the handshake message is taken out of its TLS
record. The destination connection ID is 8 random bytes, the source
connection ID is empty, the packet number is 0 in four bytes, and PADDING
frames fill the payload. AES-128 (ECB for the header protection, GCM for the
payload) is written out here, so that the test needs no crypto package in the
guest; HKDF-SHA256 uses hmac. Every run first reproduces the client Initial
of RFC 9001 appendix A.2 byte for byte.

  quicinit.py --sni NAME --out FILE

Writes the datagram to FILE and prints one JSON line: its size, the size of
the ClientHello, its key-share groups and the length of the connection ID.
"""
import argparse
import hashlib
import hmac
import json
import secrets
import ssl
import sys

from hello import GROUPS, parse_hello

INITIAL_SALT = bytes.fromhex('38762cf7f55934b34d179ae6a4c80cadccbb7f0a')
SIZE = 1200
PN_LEN = 4
R = 0xe1 << 120


def xtime(a):
    return ((a << 1) ^ 0x1b) & 0xff if a & 0x80 else a << 1


def make_sbox():
    """The AES S-box: the inverse in GF(2^8), then the affine map."""
    exp, log, x = [0] * 255, [0] * 256, 1
    for i in range(255):
        exp[i], log[x] = x, i
        x ^= xtime(x)
    box = []
    for a in range(256):
        inv = exp[(255 - log[a]) % 255] if a else 0
        s = inv
        for k in range(1, 5):
            s ^= ((inv << k) | (inv >> (8 - k))) & 0xff
        box.append(s ^ 0x63)
    return box


SBOX = make_sbox()


def expand_key(key):
    """The eleven round keys of AES-128."""
    w = [list(key[i:i + 4]) for i in range(0, 16, 4)]
    rcon = 1
    for i in range(4, 44):
        t = list(w[i - 1])
        if i % 4 == 0:
            t = [SBOX[b] for b in t[1:] + t[:1]]
            t[0] ^= rcon
            rcon = xtime(rcon)
        w.append([a ^ b for a, b in zip(w[i - 4], t)])
    return [sum(w[r * 4:r * 4 + 4], []) for r in range(11)]


def aes_block(round_keys, block):
    """One AES-128 block, bytes i = row i % 4, column i // 4."""
    s = [b ^ k for b, k in zip(block, round_keys[0])]
    for rnd in range(1, 11):
        s = [SBOX[b] for b in s]
        s = [s[i % 4 + 4 * ((i // 4 + i % 4) % 4)] for i in range(16)]
        if rnd < 10:
            mixed = []
            for c in range(0, 16, 4):
                a = s[c:c + 4]
                x = [xtime(v) for v in a]
                mixed += [x[0] ^ x[1] ^ a[1] ^ a[2] ^ a[3], a[0] ^ x[1] ^ x[2] ^ a[2] ^ a[3],
                          a[0] ^ a[1] ^ x[2] ^ x[3] ^ a[3], x[0] ^ a[0] ^ a[1] ^ a[2] ^ x[3]]
            s = mixed
        s = [b ^ k for b, k in zip(s, round_keys[rnd])]
    return bytes(s)


def gf_mult(x, y):
    """The product in GF(2^128) with the bit order of GCM."""
    z, v = 0, y
    for i in range(127, -1, -1):
        if x >> i & 1:
            z ^= v
        v = (v >> 1) ^ R if v & 1 else v >> 1
    return z


def ghash(h, aad, data):
    y = 0
    for part in (aad, data):
        for i in range(0, len(part), 16):
            y = gf_mult(y ^ int.from_bytes(part[i:i + 16].ljust(16, b'\0'), 'big'), h)
    lengths = (len(aad) * 8).to_bytes(8, 'big') + (len(data) * 8).to_bytes(8, 'big')
    return gf_mult(y ^ int.from_bytes(lengths, 'big'), h)


def gcm_seal(key, nonce, plaintext, aad):
    """AES-128-GCM with a 96-bit nonce: the ciphertext, then the 16-byte tag."""
    rk = expand_key(key)
    h = int.from_bytes(aes_block(rk, bytes(16)), 'big')
    out = bytearray()
    for i in range(0, len(plaintext), 16):
        stream = aes_block(rk, nonce + (2 + i // 16).to_bytes(4, 'big'))
        out += bytes(a ^ b for a, b in zip(plaintext[i:i + 16], stream))
    tag = int.from_bytes(aes_block(rk, nonce + b'\0\0\0\1'), 'big') ^ ghash(h, aad, bytes(out))
    return bytes(out) + tag.to_bytes(16, 'big')


def expand_label(secret, label, length):
    """HKDF-Expand-Label of TLS 1.3 with an empty context."""
    full = b'tls13 ' + label
    info = length.to_bytes(2, 'big') + bytes([len(full)]) + full + b'\0'
    out, block, i = b'', b'', 1
    while len(out) < length:
        block = hmac.new(secret, block + info + bytes([i]), hashlib.sha256).digest()
        out, i = out + block, i + 1
    return out[:length]


def client_keys(dcid):
    """The client's Initial secret, key, IV and header protection key."""
    initial = hmac.new(INITIAL_SALT, dcid, hashlib.sha256).digest()
    secret = expand_label(initial, b'client in', 32)
    return (secret, expand_label(secret, b'quic key', 16), expand_label(secret, b'quic iv', 12),
            expand_label(secret, b'quic hp', 16))


def varint(n):
    if n < 0x40:
        return bytes([n])
    if n < 0x4000:
        return (0x4000 | n).to_bytes(2, 'big')
    raise ValueError('value too large for this encoder')


def protect(dcid, header, payload, pn):
    """The protected packet: header (packet number last, PN_LEN bytes), then
    the sealed payload; the header protection samples the 16 bytes that
    start 4 bytes after the packet number begins."""
    _, key, iv, hp = client_keys(dcid)
    nonce = bytes(a ^ b for a, b in zip(iv, pn.to_bytes(12, 'big')))
    sealed = gcm_seal(key, nonce, payload, header)
    mask = aes_block(expand_key(hp), sealed[4 - PN_LEN:4 - PN_LEN + 16])
    out = bytearray(header)
    out[0] ^= mask[0] & 0x0f
    for i in range(PN_LEN):
        out[len(header) - PN_LEN + i] ^= mask[1 + i]
    return bytes(out) + sealed


def initial(dcid, frames, pn=0):
    """A client Initial of SIZE bytes: FRAMES, then PADDING frames."""
    head = 1 + 4 + 1 + len(dcid) + 1 + 1 + 2 + PN_LEN
    room = SIZE - head - 16
    if len(frames) > room:
        raise ValueError(f'{len(frames)} bytes of frames do not fit {room}')
    header = (bytes([0xc0 | (PN_LEN - 1)]) + (1).to_bytes(4, 'big') + bytes([len(dcid)]) + dcid + b'\0'
              + varint(0) + (0x4000 | (PN_LEN + room + 16)).to_bytes(2, 'big') + pn.to_bytes(PN_LEN, 'big'))
    return protect(dcid, header, frames + bytes(room - len(frames)), pn)


A2_DCID = bytes.fromhex('8394c8f03e515708')
A2_KEYS = ('c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea',
           '1f369613dd76d5467730efcbe3b1a22d', 'fa044b2f42a3fd3b46fb255c', '9f50449e04a0e810283a1e9933adedd2')
A2_CRYPTO = bytes.fromhex('''
060040f1010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e868
04fe3a47f06a2b69484c00000413011302010000c000000010000e00000b6578
616d706c652e636f6dff01000100000a00080006001d00170018001000070005
04616c706e000500050100000000003300260024001d00209370b2c9caa47fba
baf4559fedba753de171fa71f50f1ce15d43e994ec74d748002b000302030400
0d0010000e0403050306030203080408050806002d00020101001c0002400100
3900320408ffffffffffffffff05048000ffff07048000ffff08011001048000
75300901100f088394c8f03e51570806048000ffff''')
A2_PACKET = bytes.fromhex('''
c000000001088394c8f03e5157080000449e7b9aec34d1b1c98dd7689fb8ec11
d242b123dc9bd8bab936b47d92ec356c0bab7df5976d27cd449f63300099f399
1c260ec4c60d17b31f8429157bb35a1282a643a8d2262cad67500cadb8e7378c
8eb7539ec4d4905fed1bee1fc8aafba17c750e2c7ace01e6005f80fcb7df6212
30c83711b39343fa028cea7f7fb5ff89eac2308249a02252155e2347b63d58c5
457afd84d05dfffdb20392844ae812154682e9cf012f9021a6f0be17ddd0c208
4dce25ff9b06cde535d0f920a2db1bf362c23e596d11a4f5a6cf3948838a3aec
4e15daf8500a6ef69ec4e3feb6b1d98e610ac8b7ec3faf6ad760b7bad1db4ba3
485e8a94dc250ae3fdb41ed15fb6a8e5eba0fc3dd60bc8e30c5c4287e53805db
059ae0648db2f64264ed5e39be2e20d82df566da8dd5998ccabdae053060ae6c
7b4378e846d29f37ed7b4ea9ec5d82e7961b7f25a9323851f681d582363aa5f8
9937f5a67258bf63ad6f1a0b1d96dbd4faddfcefc5266ba6611722395c906556
be52afe3f565636ad1b17d508b73d8743eeb524be22b3dcbc2c7468d54119c74
68449a13d8e3b95811a198f3491de3e7fe942b330407abf82a4ed7c1b311663a
c69890f4157015853d91e923037c227a33cdd5ec281ca3f79c44546b9d90ca00
f064c99e3dd97911d39fe9c5d0b23a229a234cb36186c4819e8b9c5927726632
291d6a418211cc2962e20fe47feb3edf330f2c603a9d48c0fcb5699dbfe58964
25c5bac4aee82e57a85aaf4e2513e4f05796b07ba2ee47d80506f8d2c25e50fd
14de71e6c418559302f939b0e1abd576f279c4b2e0feb85c1f28ff18f58891ff
ef132eef2fa09346aee33c28eb130ff28f5b766953334113211996d20011a198
e3fc433f9f2541010ae17c1bf202580f6047472fb36857fe843b19f5984009dd
c324044e847a4f4a0ab34f719595de37252d6235365e9b84392b061085349d73
203a4a13e96f5432ec0fd4a1ee65accdd5e3904df54c1da510b0ff20dcc0c77f
cb2c0e0eb605cb0504db87632cf3d8b4dae6e705769d1de354270123cb11450e
fc60ac47683d7b8d0f811365565fd98c4c8eb936bcab8d069fc33bd801b03ade
a2e1fbc5aa463d08ca19896d2bf59a071b851e6c239052172f296bfb5e724047
90a2181014f3b94a4e97d117b438130368cc39dbb2d198065ae3986547926cd2
162f40a29f0c3c8745c0f50fba3852e566d44575c29d39a03f0cda721984b6f4
40591f355e12d439ff150aab7613499dbd49adabc8676eef023b15b65bfc5ca0
6948109f23f350db82123535eb8a7433bdabcb909271a6ecbcb58b936a88cd4e
8f2e6ff5800175f113253d8fa9ca8885c2f552e657dc603f252e1a8e308f76f0
be79e2fb8f5d5fbbe2e30ecadd220723c8c0aea8078cdfcb3868263ff8f09400
54da48781893a7e49ad5aff4af300cd804a6b6279ab3ff3afb64491c85194aab
760d58a606654f9f4400e8b38591356fbf6425aca26dc85244259ff2b19c41b9
f96f3ca9ec1dde434da7d2d392b905ddf3d1f9af93d1af5950bd493f5aa731b4
056df31bd267b6b90a079831aaf579be0a39013137aac6d404f518cfd4684064
7e78bfe706ca4cf5e9c5453e9f7cfd2b8b4c8d169a44e55c88d4a9a7f9474241
e221af44860018ab0856972e194cd934''')


def self_test():
    """RFC 9001 appendix A.1 (keys) and A.2 (the client Initial, packet
    number 2)."""
    if [k.hex() for k in client_keys(A2_DCID)] != list(A2_KEYS):
        sys.exit('self-test: the Initial keys differ from RFC 9001 A.1')
    if initial(A2_DCID, A2_CRYPTO, 2) != A2_PACKET:
        sys.exit('self-test: the protected packet differs from RFC 9001 A.2')


def client_hello(name):
    """The ClientHello handshake message that OpenSSL writes for NAME."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.set_alpn_protocols(['h3'])
    ctx.set_ecdh_curve('X25519')
    incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
    tls = ctx.wrap_bio(incoming, outgoing, server_hostname=name)
    try:
        tls.do_handshake()
    except ssl.SSLWantReadError:
        pass
    record = outgoing.read()
    _, _, groups = parse_hello(record)
    return record[5:], groups


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--sni', required=True)
    parser.add_argument('--out', required=True)
    args = parser.parse_args()
    self_test()
    hello, groups = client_hello(args.sni)
    dcid = secrets.token_bytes(8)
    packet = initial(dcid, b'\x06' + varint(0) + varint(len(hello)) + hello)
    with open(args.out, 'wb') as f:
        f.write(packet)
    print(json.dumps({'size': len(packet), 'client_hello': len(hello),
                      'groups': [GROUPS.get(g, hex(g)) for g in groups], 'dcid_len': len(dcid)}, sort_keys=True))


if __name__ == '__main__':
    main()
