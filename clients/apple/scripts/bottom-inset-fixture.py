"""Start this fixture on the Mac and run the UI test on a disposable iPhone simulator.

From the repo root, run this script with python3 in one terminal, then run:
    xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
      -destination 'platform=iOS Simulator,id=<DISPOSABLE_UDID>' \
      -parallel-testing-enabled NO -only-testing:MyRSSUITests/BottomInsetTests \
      CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- test
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock
from urllib.parse import urlsplit
import json

stamp = '2026-11-02T08:00:00Z'
state = {'fail': False}
lock = Lock()

def article(id, published):
    return dict(id=id, feed_id='fixture-feed', title=f'Fixture {id}',
                url=f'https://example.invalid/{id}', published_at=published,
                first_seen_at=stamp, summary='', is_read=True, is_starred=False,
                content_source='full', content_html=''.join(
                    f'<p>Body paragraph {i} for layout verification.</p>' for i in range(1, 36)))

plain = article('plain', stamp)
plain.pop('content_html')
plain['content_text'] = '\n\n'.join(f'Plain paragraph {i} for layout verification.' for i in range(1, 36))
articles = {a['id']: a for a in [article('undated', None), article('dated', stamp), plain]}

class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        path = urlsplit(self.path).path
        if path.startswith('/api/') and self.headers.get('Authorization') != 'Bearer simulator-fixture':
            self.respond(401, {})
        elif path == '/fixture/status':
            self.respond(200, {'fixture': 'myrss-bottom-inset'})
        elif path == '/fixture/fail':
            with lock:
                state['fail'] = True
            self.respond(200, {})
        elif path in ('/health/ready', '/health/live'):
            self.respond(200, {'status': 'ok'})
        elif path == '/api/v1/me':
            self.respond(200, {'id': 'fixture-user'})
        elif path == '/api/v1/groups':
            self.respond(200, {'items': [{'id': 'fixture', 'name': 'Fixture group'}]})
        elif path == '/api/v1/subscriptions':
            with lock:
                fail = state['fail']
                state['fail'] = False
            self.respond(500 if fail else 200, {} if fail else {'items': []})
        elif path == '/api/v1/articles':
            items = [] if 'is_read=false' in self.path else list(articles.values())
            self.respond(200, {'items': items})
        elif path.rsplit('/', 1)[-1] in articles:
            self.respond(200, articles[path.rsplit('/', 1)[-1]])
        else:
            self.respond(404, {'detail': path})

    def respond(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

if __name__ == '__main__':
    ThreadingHTTPServer(('127.0.0.1', 18753), Fixture).serve_forever()
