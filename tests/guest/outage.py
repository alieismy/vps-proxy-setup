#!/usr/bin/env python3
"""VT-92's client (detailed design 9.15): one HTTP request through an HTTP
proxy every second, each on a new connection (urllib sends Connection:
close), without waiting for the one before. Prints one JSON line per
request as it ends: seq, start and end (wall clock, seconds), status, ok
(status 200 and the body is the given text, without its line end) and an
error, if any.

  outage.py --proxy 127.0.0.1:7892 --url http://probe.example/ --body 'stand-in probe.example' --count 45
"""
import argparse
import json
import threading
import time
import urllib.error
import urllib.request


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--proxy', required=True, help='HOST:PORT of the HTTP proxy')
    parser.add_argument('--url', required=True)
    parser.add_argument('--body', required=True, help='the expected body, without its line end')
    parser.add_argument('--count', type=int, required=True, help='requests, one per second')
    parser.add_argument('--timeout', type=float, default=5.0)
    args = parser.parse_args()
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({'http': 'http://' + args.proxy}))
    lock = threading.Lock()

    def one(seq):
        record = {'seq': seq, 'start': time.time(), 'status': None, 'ok': False}
        try:
            with opener.open(args.url, timeout=args.timeout) as response:
                body = response.read(4096)
                record['status'] = response.status
                record['ok'] = response.status == 200 and body.decode('utf-8', 'replace').rstrip('\n') == args.body
        except urllib.error.HTTPError as e:
            record['status'] = e.code
            record['error'] = f'HTTP {e.code}'
        except Exception as e:  # each failure is a result to record, whatever its kind
            record['error'] = f'{type(e).__name__}: {e}'
        record['end'] = time.time()
        with lock:
            print(json.dumps(record, sort_keys=True), flush=True)

    begin = time.monotonic()
    threads = []
    for seq in range(args.count):
        delay = begin + seq - time.monotonic()
        if delay > 0:
            time.sleep(delay)
        thread = threading.Thread(target=one, args=(seq,))
        thread.start()
        threads.append(thread)
    for thread in threads:
        thread.join()


if __name__ == '__main__':
    main()
