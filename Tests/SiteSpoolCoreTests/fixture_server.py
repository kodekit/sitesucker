"""A small website with awkward corners. Prints its port, then serves until stdin closes."""
import base64, gzip, os, socketserver, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
MOD = "Wed, 01 Jan 2025 10:00:00 GMT"
hits, lock = {}, threading.Lock()

def html(body, head=""):
    return ("text/html; charset=utf-8", f"<!DOCTYPE html><html><head><title>T</title>{head}</head><body>{body}</body></html>".encode())

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    wbufsize = 65536   # one packet per response; otherwise delayed ACKs cost 40 ms each
    def log_message(self, *a): pass

    def send(self, status, ctype=None, body=b"", **headers):
        self.send_response(status)
        if ctype: self.send_header("Content-Type", ctype)
        for k, v in headers.items(): self.send_header(k.replace("_", "-"), v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        port = self.server.server_address[1]
        path = self.path
        with lock:
            hits[path] = hits.get(path, 0) + 1
            n = hits[path]
        other = f"http://localhost:{port}"
        pages = {
            "/": html(f'''<a href="/about">About</a> <a href='docs/?a=1&amp;b=2#sec'>Docs</a> <a href="/old">Old</a>
                <a href=/private/x.html>Private</a> <a href="{other}/ext.html">External</a> <a href="mailto:a@b.c">m</a>
                <a href="/missing">Missing</a> <a href="/logout">Log out</a> <a href="/nf" rel="nofollow">nf</a> <a href="#top">top</a>
                <img src="/img/a.png" srcset="/img/a.png 1x, /img/b%20c.png 2x"><img src="{other}/cdn/pic.png" integrity="sha256-x" crossorigin>
                <img src="/img/lazy.gif" data-src="/img/real.png"><div style="background:url(&quot;/img/bg.png&quot;)"></div>
                <!-- <a href="/commented">no</a> --><script>var s = '<a href="/in-script">no</a>';</script>
                <a href="/fake">not a directory</a><a href="/fake/child.html">child</a><a href="/Case.html">C</a><a href="/case.html">c</a>
                <form action="/search"></form>''',
                '<link rel="stylesheet" href="/css/main.css?v=1" integrity="sha256-abc"><meta http-equiv="Content-Security-Policy" content="default-src \'none\'">'),
            "/about": html('<a href="/">Home</a><a href="/deep/1">Deep</a>'),
            "/docs/?a=1&b=2": html('<base href="/docs/sub/"><a href="page.html">Page</a>'),
            "/docs/sub/page.html": html("page"),
            "/new.html": html('new <a href="/about">a</a>'),
            "/private/x.html": html("secret"),
            "/ext.html": html('<a href="/ext2.html">more</a>'), "/ext2.html": html("ext2"),
            "/nf": html("nf"), "/logout": html("bye"), "/commented": html("commented"),
            "/fake/child.html": html("child"), "/Case.html": html("upper"), "/case.html": html("lower"),
            "/deep/1": html('<a href="/deep/2">2</a>'), "/deep/2": html('<a href="/deep/3">3</a>'), "/deep/3": html("end"),
            "/latin": ("text/html", '<html><head></head><body><a href="/caf\xe9.html">caf\xe9</a></body></html>'.encode("latin-1")),
            "/caf%C3%A9.html": html("coffee"),
            "/cyr": ("text/html; charset=windows-1251", '<html><head></head><body>Привет <a href="/about">x</a></body></html>'.encode("cp1251")),
            "/u16": ("text/html", '<html><head></head><body>☃ <a href="/about">x</a></body></html>'.encode("utf-16")),
            "/evil": html(f'<img src="/%2e%2e/%2e%2e/evil1.png"><img src="/..%2f..%2fevil2.png"><img src="/.sitespool.json"><a href="http://localhost:{port}/x%00y.png">n</a>'),
            "/enc": html('<img src="/disp"><img src="/trunc.png"><img src="/flaky.png"><img src="/big.bin">'),
            "/auth": None,
            "/sitemap.xml": ("application/xml", f'<sitemapindex><sitemap><loc>http://127.0.0.1:{port}/sm.xml.gz</loc></sitemap><sitemap><loc>http://127.0.0.1:{port}/sm2.xml</loc></sitemap></sitemapindex>'.encode()),
            "/sm2.xml": ("application/xml", f'<urlset><url><loc>http://127.0.0.1:{port}/orphan?x=1&amp;y=2</loc></url></urlset>'.encode()),
            "/sm.xml.gz": ("application/gzip", gzip.compress(f'<urlset><url><loc>http://127.0.0.1:{port}/zipped</loc></url></urlset>'.encode())),
            "/zipped": html("zipped"),
            "/orphan?x=1&y=2": html("orphan"),
            "/js": html('<p id="p"></p><script>document.getElementById("p").innerHTML = "made" + " by script <a href=/from-" + "script>x</a>";</script>'),
            "/from-script": html("found"),
            "/many": html("".join(f'<a href="/n/{i}">{i}</a>' for i in range(300))),
            "/css/main.css?v=1": ("text/css", b'@import "extra.css"; @namespace url(http://www.w3.org/1999/xhtml);\n.a{background:url( ../img/css.png )} .b{src:url("/f/x.woff2?#iefix")} /* url(/no.png) */'),
            "/css/extra.css": ("text/css", b".z{background:url('../img/deep.png')}"),
            "/robots.txt": ("text/plain", b"User-agent: *\nDisallow: /private/\n"),
        }
        if path == "/old": return self.send(301, Location="/new.html")
        if path == "/loop1": return self.send(302, Location="/loop2")
        if path == "/loop2": return self.send(302, Location="/loop1")
        if path == "/cookie":
            if "seen=1" in self.headers.get("Cookie", ""): return self.send(200, *html("cookie ok"))
            return self.send(302, Location="/cookie", Set_Cookie="seen=1; Path=/")
        if path == "/auth":
            if self.headers.get("Authorization") == "Basic " + base64.b64encode(b"me:pw").decode(): return self.send(200, *html("welcome"))
            return self.send(401, "text/html", b"no", WWW_Authenticate='Basic realm="Area"')
        if path == "/disp": return self.send(200, "application/pdf", b"%PDF-", Content_Disposition='attachment; filename="../../rep ort.pdf"')
        if path == "/flaky.png" and n < 3: return self.send(503, "text/plain", b"busy", Retry_After="0")
        if path == "/trunc.png":
            self.send_response(200); self.send_header("Content-Type", "image/png"); self.send_header("Content-Length", "5000"); self.end_headers()
            self.wfile.write(PNG); self.close_connection = True; return
        if path == "/big.bin": return self.send(200, "application/octet-stream", b"x" * 300_000)
        if path == "/slow": 
            import time; time.sleep(8); return self.send(200, *html("slow"))
        if path == "/hits": return self.send(200, "text/plain", repr(sorted(hits.items())).encode())
        if path == "/fake": return self.send(200, "application/x-thing", b"raw")
        if path.startswith("/n/"): return self.send(200, *html(path))
        if path in pages:
            ctype, body = pages[path]
            if self.headers.get("If-Modified-Since") == MOD: return self.send(304)
            return self.send(200, ctype, body, Last_Modified=MOD)
        if path.split("?")[0].endswith((".png", ".gif", ".woff2", ".json")): return self.send(200, "image/png", PNG, Last_Modified=MOD)
        self.send(404, *html("not found"))

class Server(ThreadingHTTPServer):
    def server_bind(self):
        # The inherited version looks up the host name, which takes 35 seconds on some Macs.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

s = Server(("127.0.0.1", 0), H)
s.daemon_threads = True
s.request_queue_size = 128
print(s.server_address[1], flush=True)
threading.Thread(target=lambda: (sys.stdin.read(), os._exit(0)), daemon=True).start()
s.serve_forever()
