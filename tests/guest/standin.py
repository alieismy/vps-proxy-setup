#!/usr/bin/env python3
"""Target stand-in for the VM tests (detailed design 9.2).

Serves target.example, other.example and probe.example with TLS 1.3, h2 and
HTTP/1.1 from one certificate of the per-run test CA, each host with its own
fixed body; and the same hosts in plain HTTP/1.1 on --http-port, routed by
Host (probe.example over the proxy from M2, verification plan 3.6).
--mode strict routes by SNI and ignores Host and :authority; --mode cross
routes by Host or :authority, as a server that mixes virtual hosts would, so
that the cross-authority probes of target-check have something to find
(VT-81). An unknown host gets 404. --large puts the same 4 MiB in front of
every body and 32 MiB after it: the bodies differ only past the 4 MiB that
target-check reads (detailed design 5), so they compare equal if, and only
if, it stops there, and a client that stops leaves most of each body unsent.
--early, with --large, moves the difference one byte earlier, to the last byte
that target-check reads, so the bodies compare equal only if it reads less.
--http1-only offers only http/1.1 in ALPN, so an h2 client falls back to it.
--curve NAME offers only that key exchange group, in TLS 1.3 as in TLS 1.2
(VT-80: a stand-in without X25519). --root-redirect LOCATION answers / with a
302 to LOCATION, and --root-status CODE answers / with CODE; other paths are
served as usual, so a redirect to /ok ends in 200 (VT-80).
--delay SECONDS holds every HTTP response that long; --arrivals FILE gets a
line as each request arrives, before that wait, so that a client can be
interrupted while it waits for the response.
--host NAME (repeatable) adds a host whose body is "stand-in NAME"; the FR-13
cases use it for the domains they pick at run time (verification plan 3.6).
--listen6 ADDRESS also serves the plain HTTP port on that IPv6 address, and
--udp-port PORT echoes UDP datagrams on --listen and on --listen6: the
dual-stack stand-in of the FR-13 cases. --tls6 serves the TLS port on the
--listen6 address as well (the IPv6 part of VT-80).

Every TCP connection is logged as one JSON line: time, peer, SNI, ALPN and,
for each request, the protocol, the Host or :authority received, the path,
the status and whether the body was sent to the end. The authority actually
received is the evidence of DO-8. A connection also logs its local address,
and every UDP datagram one line with the local and the peer address and its
size: the address family on the stand-in's side is evidence for FR-13.
"""
import argparse
import json
import socket
import ssl
import threading
import time

import h2.config
import h2.connection
import h2.events
import h2.exceptions

BODIES = {
    'target.example': b'stand-in target.example\n',
    'other.example': b'stand-in other.example\n',
    'probe.example': b'stand-in probe.example\n',
}
REASONS = {200: 'OK', 302: 'Found', 403: 'Forbidden', 404: 'Not Found'}
PREFIX = 4 << 20  # VPS_BODY_MAX in lib/vps-proxy-setup/target.sh
LARGE = 32 << 20


def text(value):
    return value.decode('latin-1') if isinstance(value, bytes) else value


class StandIn:
    def __init__(self, args):
        self.mode = args.mode
        self.large = args.large
        self.delay = args.delay
        self.arrivals = args.arrivals
        self.root_redirect = args.root_redirect
        self.root_status = args.root_status
        # Large: the host name sits right at PREFIX (one byte before it with
        # --early), and the two names differ in their first byte.
        split = PREFIX - 1 if args.early else PREFIX
        bodies = dict(BODIES, **{name: f'stand-in {name}\n'.encode() for name in args.host})
        self.bodies = {name: b'.' * split + name.encode() + b'.' * LARGE if args.large else body
                       for name, body in bodies.items()}
        self.log_path = args.log
        self.log_lock = threading.Lock()
        self.sni = {}
        self.sni_lock = threading.Lock()
        self.ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.ctx.minimum_version = ssl.TLSVersion.TLSv1_3
        self.ctx.load_cert_chain(args.cert, args.key)
        self.ctx.set_alpn_protocols(['http/1.1'] if args.http1_only else ['h2', 'http/1.1'])
        if args.curve:
            # SSL_CTX_set1_groups with OpenSSL 3: the groups of TLS 1.3 too.
            self.ctx.set_ecdh_curve(args.curve)
        self.ctx.sni_callback = self.on_sni

    def on_sni(self, conn, name, _ctx):
        with self.sni_lock:
            self.sni[id(conn)] = name

    def log(self, record):
        with self.log_lock, open(self.log_path, 'a', encoding='utf-8') as f:
            f.write(json.dumps(record, sort_keys=True) + '\n')

    def arrived(self, proto):
        if self.arrivals:
            with self.log_lock, open(self.arrivals, 'a', encoding='utf-8') as f:
                f.write(f'{time.time():.3f} {proto}\n')

    def route(self, sni, host, plain=False, path='/'):
        """(status, body, extra headers) of a request."""
        name = sni if self.mode == 'strict' and not plain else (host or '').rsplit(':', 1)[0].lower()
        body = self.bodies.get(name or '')
        if body and not plain and path == '/':
            if self.root_redirect:
                return 302, b'', [('location', self.root_redirect)]
            if self.root_status:
                return self.root_status, b'forbidden\n', []
        return (200, body, []) if body else (404, b'not found\n', [])

    @staticmethod
    def h2_body(conn, h2c, stream_id, body):
        """Send BODY in frames within the flow-control window, reading the
        client's WINDOW_UPDATE frames while the window is closed."""
        view = memoryview(body)
        while view:
            size = min(len(view), h2c.local_flow_control_window(stream_id), h2c.max_outbound_frame_size)
            if size == 0:
                conn.sendall(h2c.data_to_send())
                data = conn.recv(65535)
                if not data:
                    raise ConnectionError('closed while the flow-control window was closed')
                h2c.receive_data(data)
                continue
            h2c.send_data(stream_id, view[:size].tobytes())
            view = view[size:]
            conn.sendall(h2c.data_to_send())
        h2c.end_stream(stream_id)

    def http1(self, conn, sni, record):
        data = b''
        while b'\r\n\r\n' not in data and len(data) < 65536:
            chunk = conn.recv(4096)
            if not chunk:
                return
            data += chunk
        lines = data.split(b'\r\n\r\n', 1)[0].decode('latin-1').split('\r\n')
        words = lines[0].split(' ')
        headers = {}
        for line in lines[1:]:
            key, _, value = line.partition(':')
            headers[key.strip().lower()] = value.strip()
        host = headers.get('host', '')
        path = words[1] if len(words) > 1 else ''
        status, body, extra = self.route(sni, host, record.get('plain', False), path)
        self.arrived('http/1.1')
        time.sleep(self.delay)
        # Logged before the body: a client that stops reading ends the send.
        request = {'proto': 'http/1.1', 'host': host, 'path': path, 'status': status, 'complete': False}
        record['requests'].append(request)
        fields = ''.join(f'{key}: {value}\r\n' for key, value in extra)
        conn.sendall(f'HTTP/1.1 {status} {REASONS[status]}\r\nContent-Type: text/plain\r\n{fields}'
                     f'Content-Length: {len(body)}\r\nConnection: close\r\n\r\n'.encode())
        conn.sendall(body)
        request['complete'] = True

    def http2(self, conn, sni, record):
        h2c = h2.connection.H2Connection(config=h2.config.H2Configuration(client_side=False))
        h2c.initiate_connection()
        conn.sendall(h2c.data_to_send())
        while True:
            data = conn.recv(65535)
            if not data:
                return
            try:
                events = h2c.receive_data(data)
            except h2.exceptions.ProtocolError as e:
                record['error'] = f'h2: {e}'
                return
            for event in events:
                if isinstance(event, h2.events.RequestReceived):
                    headers = {text(k): text(v) for k, v in event.headers}
                    authority = headers.get(':authority', '')
                    path = headers.get(':path', '')
                    status, body, extra = self.route(sni, authority, path=path)
                    self.arrived('h2')
                    time.sleep(self.delay)
                    request = {'proto': 'h2', 'authority': authority, 'host': headers.get('host'),
                               'path': path, 'status': status, 'complete': False}
                    record['requests'].append(request)
                    h2c.send_headers(event.stream_id, [(':status', str(status)), ('content-type', 'text/plain'),
                                                       *extra, ('content-length', str(len(body)))])
                    try:
                        self.h2_body(conn, h2c, event.stream_id, body)
                    except h2.exceptions.ProtocolError as e:
                        # The client reset the stream while the body was being sent.
                        record['error'] = f'h2: {e}'
                        return
                    request['complete'] = True
                elif isinstance(event, h2.events.ConnectionTerminated):
                    conn.sendall(h2c.data_to_send())
                    return
            out = h2c.data_to_send()
            if out:
                conn.sendall(out)

    def serve(self, raw, peer, plain=False):
        local = raw.getsockname()
        record = {'time': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'mode': self.mode,
                  'peer': f'{peer[0]}:{peer[1]}', 'local': f'{local[0]}:{local[1]}', 'requests': []}
        if self.large:
            record['large'] = True
        conn = None
        try:
            raw.settimeout(20)
            if plain:
                record.update(plain=True, sni=None, port=raw.getsockname()[1])
                self.http1(raw, None, record)
                return
            conn = self.ctx.wrap_socket(raw, server_side=True, do_handshake_on_connect=False)
            conn.do_handshake()
            with self.sni_lock:
                sni = self.sni.pop(id(conn), None)
            record.update(sni=sni, alpn=conn.selected_alpn_protocol(), tls=conn.version())
            if record['alpn'] == 'h2':
                self.http2(conn, sni, record)
            else:
                self.http1(conn, sni, record)
        except (OSError, ssl.SSLError) as e:
            record['error'] = f'{type(e).__name__}: {e}'
        finally:
            with self.sni_lock:
                record.setdefault('sni', self.sni.pop(id(conn), None) if conn else None)
            (conn or raw).close()
            self.log(record)

    def echo(self, sock):
        local = sock.getsockname()
        while True:
            data, peer = sock.recvfrom(65535)
            self.log({'time': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'udp': True,
                      'local': f'{local[0]}:{local[1]}', 'peer': f'{peer[0]}:{peer[1]}', 'size': len(data)})
            sock.sendto(data, peer)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--mode', choices=['strict', 'cross'], required=True)
    parser.add_argument('--large', action='store_true',
                        help='the same 4 MiB before every body and 32 MiB after it')
    parser.add_argument('--early', action='store_true', help='with --large, the bodies differ one byte earlier')
    parser.add_argument('--http1-only', action='store_true', help='offer only http/1.1 in ALPN')
    parser.add_argument('--curve', help='offer only this key exchange group, e.g. prime256v1')
    parser.add_argument('--root-redirect', help='answer / with a 302 to this location')
    parser.add_argument('--root-status', type=int, choices=[403], help='answer / with this status')
    parser.add_argument('--delay', type=float, default=0, help='seconds to hold every HTTP response')
    parser.add_argument('--arrivals', help='file that gets a line as each request arrives')
    parser.add_argument('--listen', default='198.51.100.2')
    parser.add_argument('--listen6', help='also serve plain HTTP, and UDP with --udp-port, on this IPv6 address')
    parser.add_argument('--udp-port', type=int, help='echo UDP datagrams on this port')
    parser.add_argument('--tls6', action='store_true', help='serve the TLS port on the --listen6 address too')
    parser.add_argument('--host', action='append', default=[], help='another host, body "stand-in HOST"')
    parser.add_argument('--port', type=int, default=443)
    parser.add_argument('--http-port', type=int, default=80, help='plain HTTP/1.1, routed by Host')
    parser.add_argument('--cert', required=True, help='leaf certificate followed by the test CA')
    parser.add_argument('--key', required=True)
    parser.add_argument('--log', required=True)
    args = parser.parse_args()
    if args.tls6 and not args.listen6:
        parser.error('--tls6 needs --listen6')
    server = StandIn(args)
    addresses = [(socket.AF_INET, args.listen)] + ([(socket.AF_INET6, args.listen6)] if args.listen6 else [])
    plains = [socket.create_server((address, args.http_port), family=family, backlog=64)
              for family, address in addresses]
    udps = []
    for family, address in addresses if args.udp_port else []:
        udp = socket.socket(family, socket.SOCK_DGRAM)
        udp.bind((address, args.udp_port))
        udps.append(udp)
    tls6 = [socket.create_server((args.listen6, args.port), family=socket.AF_INET6, backlog=64)] if args.tls6 else []
    with socket.create_server((args.listen, args.port), backlog=64) as sock:
        server.log({'time': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'mode': args.mode, 'event': 'start'})

        def accept(listener, is_plain):
            while True:
                raw, peer = listener.accept()
                threading.Thread(target=server.serve, args=(raw, peer, is_plain), daemon=True).start()

        for plain in plains:
            threading.Thread(target=accept, args=(plain, True), daemon=True).start()
        for listener in tls6:
            threading.Thread(target=accept, args=(listener, False), daemon=True).start()
        for udp in udps:
            threading.Thread(target=server.echo, args=(udp,), daemon=True).start()
        accept(sock, False)


if __name__ == '__main__':
    main()
