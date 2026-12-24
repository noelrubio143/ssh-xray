#!/bin/bash
# AMBER subscriber panel para sa ssh-xray. Gamit: PANEL_SECRET=xxx BACKEND_URL=https://xxx.vercel.app bash panel-install.sh
[ "$(id -u)" = 0 ] || { echo "Run as root"; exit 1; }
[ -f /usr/local/etc/xray/config.json ] || { echo "Patakbuhin muna ang install.sh"; exit 1; }
F=/etc/trial-portal.secret; B=/etc/trial-portal.backend; PORT="${PORT:-8090}"
S="${PANEL_SECRET:-$(sed -n 's/^PANEL_SECRET=//p' $F 2>/dev/null)}"
U="${BACKEND_URL:-$(cat $B 2>/dev/null)}"
[ -n "$S" ] || read -rp "PANEL_SECRET (kapareho ng sa Vercel): " S
[ -n "$U" ] || read -rp "Backend URL (https://xxx.vercel.app): " U
[ "${#S}" -ge 24 ] && [[ "$U" == https://* ]] || { echo "Kailangan: secret na 24+ characters at https na backend URL"; exit 1; }
( umask 077; echo "PANEL_SECRET=$S" > $F; echo "$U" > $B )
IP=$(curl -s --connect-timeout 5 https://api.ipify.org); [ -n "$IP" ] || { echo "Hindi makuha ang IP"; exit 1; }
mkdir -p /opt/amber-panel /etc/amber-vpn
cat > /opt/amber-panel/panel.py <<'PANEL_PY'
#!/usr/bin/env python3
import os, re, json, time, hmac, hashlib, base64, secrets, threading, subprocess, uuid, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs
PORT = int(os.environ.get("PORT", 8090))
DAYS = int(os.environ.get("TRIAL_DAYS", 3))
IP = os.environ.get("SERVER_IP", "")
XCONF = "/usr/local/etc/xray/config.json"
XDB, SDB = "/etc/amber-vpn/xray-users.db", "/etc/amber-vpn/ssh-users.db"
SPASS = "/etc/amber-vpn/ssh-pass.db"
DB = "/var/lib/amber-panel/db.json"
make_lock = threading.Lock()
# ---------- Subscriber gate ----------
# The AMBER app asks the backend for a short-lived one-time token (signed with PANEL_SECRET) and opens
# http://host:PORT/?t=TOKEN. We verify it, set a session cookie and redirect. No valid cookie = 403.
# Empty PANEL_SECRET = gate OFF (old behaviour).
PANEL_SECRET = os.environ.get("PANEL_SECRET", "").strip()
SESS_FILE = os.environ.get("SESS_FILE", "/var/lib/amber-panel/sess.json")
SESSION_MAX_MIN = float(os.environ.get("SESSION_MAX_MIN", 1))   # 1 minute lang ang session
SESSION_MAX_H = SESSION_MAX_MIN / 60.0
# Live subscription re-check: every request with a session cookie is verified against the backend
# (cached 60s). Set BACKEND_URL (env) or put the URL in /etc/trial-portal.backend, e.g. https://xxxx.vercel.app
def _backend_url():
    u = os.environ.get("BACKEND_URL", "").strip()
    if not u:
        try: u = open("/etc/trial-portal.backend").read().strip()
        except Exception: u = ""
    return u.rstrip("/")
BACKEND_URL = _backend_url()
_subcache = {}
def backend_active(uid):
    """True only if the backend says this user's subscription is active RIGHT NOW."""
    if not BACKEND_URL: return False           # walang backend -> sarado
    if not re.fullmatch(r"[A-Za-z0-9-]{8,64}", str(uid)): return False
    now = time.time(); c = _subcache.get(uid)
    if c and now - c[1] < 60: return c[0]
    try:
        import urllib.request
        with urllib.request.urlopen(urllib.request.Request(BACKEND_URL + "/user-status/" + uid, headers={"User-Agent": "Mozilla/5.0"}), timeout=4) as r:
            ok = bool(json.load(r).get("active"))
    except Exception as ex:
        why("backend check failed: %r" % ex)
        return c[0] if c else False             # backend down: keep last known answer, else deny
    _subcache[uid] = (ok, now)
    if not ok: why("subscription not active for %s" % uid[:8])
    return ok
sess_lock = threading.Lock()
relay_lock = threading.Lock(); relay_hits = {}
DENY_HTML = ("<!DOCTYPE html><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>"
             "<title>Subscribers only</title><body style='font-family:system-ui;background:#0f1115;color:#f2f2f2;"
             "display:flex;min-height:100vh;align-items:center;justify-content:center;text-align:center;padding:24px'>"
             "<div><h2>Subscribers only</h2><p>Buksan ang panel na ito mula sa AMBER app (Panel button).<br>"
             "Open this panel from the AMBER app.</p></div>")

def b64u(b): return base64.urlsafe_b64encode(b).decode().rstrip("=")
def unb64u(s): return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
def sign(p): return b64u(hmac.new(PANEL_SECRET.encode(), p.encode(), hashlib.sha256).digest())
def pack(obj):
    p = b64u(json.dumps(obj, separators=(",", ":")).encode()); return p + "." + sign(p)
def unpack(tok):
    try:
        p, sg = tok.split(".")
        if not hmac.compare_digest(sg, sign(p)): return None
        d = json.loads(unb64u(p)); return d if isinstance(d, dict) else None
    except Exception: return None

def sess_load():
    try: return json.load(open(SESS_FILE))
    except Exception: return {"sid": {}, "used": {}}

def sess_save(s):
    os.makedirs(os.path.dirname(SESS_FILE), mode=0o700, exist_ok=True)
    json.dump(s, open(SESS_FILE, "w")); os.chmod(SESS_FILE, 0o600)

def ts(v):
    """Tolerant timestamp -> epoch seconds. Accepts seconds, milliseconds, numeric strings or ISO-8601 strings."""
    if isinstance(v, (int, float)) or (isinstance(v, str) and re.fullmatch(r"\d+(\.\d+)?", v.strip())):
        x = float(v); return x / 1000.0 if x > 1e11 else x
    from datetime import datetime, timezone
    t = str(v).strip().replace("Z", "+00:00")
    d = datetime.fromisoformat(t)
    if d.tzinfo is None: d = d.replace(tzinfo=timezone.utc)
    return d.timestamp()

def why(msg):
    print("[gate] denied: " + msg, flush=True)   # visible with: journalctl -u trial-portal -e

def redeem(tok):
    """Valid one-time token -> (session cookie value, seconds) or None. Newest session per subscriber wins."""
    d = unpack(tok); now = time.time()
    try:
        if not d: why("bad signature (PANEL_SECRET differs from the backend) or malformed token"); return None
        if d.get("a") != "panel" or not d.get("d") or not d.get("n"): why("token missing a/d/n fields: %s" % sorted(d.keys())); return None
        if ts(d["e"]) < now: why("token expired (or server clock is off)"); return None
        exp = now + SESSION_MAX_H * 3600
        if d.get("se"): exp = min(exp, ts(d["se"]))
        if exp <= now: why("subscription expiry already passed: se=%r" % d.get("se")); return None
        with sess_lock:
            s = sess_load()
            s["used"] = {n: e for n, e in s["used"].items() if ts(e) > now}
            if d["n"] in s["used"]: why("token already used (one-time)"); return None
            s["used"][d["n"]] = d["e"]
            s["sid"] = {k: v for k, v in s["sid"].items() if v[1] > now}
            sid = secrets.token_urlsafe(12); s["sid"][d["d"]] = [sid, exp]
            sess_save(s)
        return pack({"a": "sess", "d": d["d"], "s": sid, "e": int(exp)}), int(exp - now)
    except Exception as ex:
        why("exception %r (se=%r e=%r)" % (ex, (d or {}).get("se"), (d or {}).get("e"))); return None



def sh(*a, **k): return subprocess.run(a, check=True, capture_output=True, text=True, **k)

def xray_edit(change):
    c = json.load(open(XCONF)); change(c["inbounds"])
    tmp = "/tmp/amber-panel-xray.json"
    with open(tmp, "w") as f: json.dump(c, f, indent=2)
    sh("xray", "run", "-test", "-config", tmp)
    with open(XCONF, "w") as f: f.write(open(tmp).read())
    os.remove(tmp); sh("systemctl", "restart", "xray")

def drop_line(path, user):
    try: L = [x for x in open(path) if x.split()[:1] != [user]]
    except FileNotFoundError: L = []
    with open(path, "w") as f: f.writelines(L)

def drop_pass(user):
    try: L = [x for x in open(SPASS) if x.split(":", 1)[0] != user]
    except FileNotFoundError: L = []
    with open(SPASS, "w") as f: f.writelines(L)
    os.chmod(SPASS, 0o600)

def uname(key, e): return e.get("user") or "p" + hashlib.sha256(key.encode()).hexdigest()[:9]

def dbload():
    try: return json.load(open(DB))
    except Exception: return {}

def dbsave(db):
    os.makedirs(os.path.dirname(DB), mode=0o700, exist_ok=True)
    with open(DB, "w") as f: json.dump(db, f)
    os.chmod(DB, 0o600)

def remove(kind, user):
    if kind == "ssh":
        subprocess.run(["pkill", "-KILL", "-u", user], capture_output=True)
        subprocess.run(["userdel", "-f", user], capture_output=True)
        drop_line(SDB, user); drop_pass(user)
    else:
        i = ["vless", "vmess", "trojan"].index(kind)
        def change(inb):
            cl = inb[i]["settings"]["clients"]
            cl[:] = [x for x in cl if x.get("email") != user]
        xray_edit(change); drop_line(XDB, user)

def taken(kind, user):
    if kind == "ssh": return subprocess.run(["id", user], capture_output=True).returncode == 0
    inb = json.load(open(XCONF))["inbounds"]
    return any(x.get("email") == user for n in inb[:3] for x in n["settings"]["clients"])

def slip_domain():
    try:
        m = re.search(r'^DOMAIN="?([^"\n]+)', open("/etc/slipstream-rust/slipstream-rust-all.conf").read(), re.M)
        return m.group(1) if m else ""
    except OSError: return ""

def mine(uid):
    db = dbload(); today = str(datetime.date.today())
    return {k: db[uid + ":" + k] for k in ("ssh", "vless", "vmess", "trojan") if db.get(uid + ":" + k, {}).get("exp", "") >= today}

def delete(uid, kind):
    with make_lock:
        db = dbload(); key = uid + ":" + kind
        if key in db:
            remove(kind, uname(key, db[key])); del db[key]; dbsave(db)

def create(uid, kind, user, pw):
    """Isang account kada subscriber kada uri. -> (entry, error)"""
    with make_lock:
        db = dbload(); key = uid + ":" + kind; today = datetime.date.today()
        old = db.get(key)
        if old and old["exp"] >= str(today): return old, None
        if not re.fullmatch(r"[a-z][a-z0-9]{2,11}", user): return None, "Username: 3-12 letra/numero, letra ang una."
        if kind == "ssh" and not re.fullmatch(r"[A-Za-z0-9._@-]{4,32}", pw): return None, "Maglagay ng password: 4-32 letra, numero, . _ @ -"
        if old: remove(kind, uname(key, old)); del db[key]; dbsave(db)
        if taken(kind, user): return None, "May gumagamit na ng username na iyan."
        exp = str(today + datetime.timedelta(days=DAYS))
        if kind == "ssh":
            sh("useradd", "-M", "-s", "/bin/false", "-e", str(today + datetime.timedelta(days=DAYS + 1)), user)
            sh("chpasswd", input=f"{user}:{pw}\n")
            drop_line(SDB, user); open(SDB, "a").write(f"{user} {exp}\n")
            drop_pass(user); open(SPASS, "a").write(f"{user}:{pw}\n")
            text = (f"Host: {IP}\nPorts: 80, 443, 8080\nUsername: {user}\nPassword: {pw}\n"
                    f"Payload: GET / HTTP/1.1[crlf]Host: {IP}[crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf][crlf]")
        else:
            i = ["vless", "vmess", "trojan"].index(kind); new = str(uuid.uuid4())
            def change(inb):
                cl = inb[i]["settings"]["clients"]
                cl[:] = [x for x in cl if x.get("email") != user]
                cl.append({("password" if kind == "trojan" else "id"): new, "email": user})
            xray_edit(change)
            drop_line(XDB, user); open(XDB, "a").write(f"{user} {kind} {new} {exp}\n")
            q = "security=tls&allowInsecure=1&type=ws"
            if kind == "vless": text = f"vless://{new}@{IP}:443?path=%2Fvless&encryption=none&{q}#{user}"
            elif kind == "trojan": text = f"trojan://{new}@{IP}:443?path=%2Ftrojan-ws&{q}#{user}"
            else:
                j = dict(v="2", ps=user, add=IP, port="443", id=new, aid="0", scy="auto", net="ws", type="none",
                         host=IP, path="/vmess", tls="tls", sni=IP); j["skip-cert-verify"] = True
                text = "vmess://" + base64.b64encode(json.dumps(j).encode()).decode()
        try:
            d = re.search(r'^DOMAIN="?([^"\n]+)', open("/etc/slipstream-rust/slipstream-rust-all.conf").read(), re.M)
            if d: text += "\nSlipstream domain: " + d.group(1)
        except OSError: pass
        db[key] = {"user": user, "exp": exp, "text": text}; dbsave(db)
        return db[key], None

PAGE = """<!DOCTYPE html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
<title>AMBER Panel</title><style>body{font-family:system-ui;background:#0f1115;color:#f2f2f2;max-width:480px;margin:auto;padding:20px}
button{width:100%;padding:14px;margin:6px 0;border:0;border-radius:10px;background:#ffb300;font-weight:700}
pre{white-space:pre-wrap;word-break:break-all;background:#1b1e26;padding:12px;border-radius:10px;user-select:all}</style>
<style>input{width:100%;box-sizing:border-box;padding:14px;border-radius:10px;border:0;margin:4px 0}</style>
<h2>AMBER Panel</h2><div id=e></div><div id=l></div>
<script>const K=['ssh','vless','vmess','trojan'];
async function api(p,b){let r=await fetch(p,b?{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(b)}:undefined);
let j=await r.json();if(j.error)throw new Error(j.error);return j}
function add(tag,t){let x=document.createElement(tag);if(t)x.textContent=t;l.appendChild(x);return x}
function btn(t,f){let b=add('button',t);b.onclick=async()=>{b.disabled=true;e.textContent='';
try{await f(b)}catch(x){e.textContent=x.message}b.disabled=false}}
function home(){l.textContent='';e.textContent='';for(let k of K)btn(k.toUpperCase(),()=>show(k));btn('SLIPSTREAM',slip)}
async function slip(){let j=await api('/api/slip');l.textContent='';add('h3','SLIPSTREAM');
add('pre',j.domain?'Domain: '+j.domain+'\\nPara sa SSH at Xray (WebSocket). Gumawa muna ng account.':'Hindi pa naka-install ang slipstream sa server.');btn('Bumalik',async()=>home())}
async function show(k){let a=(await api('/api/list'))[k],n=k.toUpperCase();l.textContent='';add('h3',n);
if(a){add('pre',a.text+'\\nExpiry: '+a.exp);
btn('Delete',async b=>{if(!b.dataset.ok){b.dataset.ok=1;b.textContent='Pindutin ulit para burahin';return}
await api('/api/delete',{kind:k});await show(k)})}
else{let u=add('input'),w=null;u.placeholder='Username (3-12 letra/numero)';u.autocapitalize='none';
if(k=='ssh'){w=add('input');w.placeholder='Password (4-32)';w.autocapitalize='none'}
btn('Gumawa ng '+n,async()=>{await api('/api/create',{kind:k,user:u.value.trim().toLowerCase(),password:w?w.value:''});await show(k)})}
btn('Bumalik',async()=>home())}
home()</script>"""

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body, ctype="application/json", headers=()):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store"); self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def err(self, code, msg): self.send(code, json.dumps({"error": msg}))
    def sub_ok(self):
        m = re.search(r"(?:^|;\s*)tp_sub=([A-Za-z0-9_.-]{20,800})", self.headers.get("Cookie", ""))
        d = unpack(m.group(1)) if m else None
        try:
            if not d or d.get("a") != "sess" or float(d["e"]) < time.time(): return False
            with sess_lock: cur = sess_load()["sid"].get(d["d"])
            return bool(cur) and hmac.compare_digest(str(cur[0]), str(d["s"])) and backend_active(d["d"])
        except Exception: return False
    def deny(self):
        if self.path.startswith("/api/"): return self.err(403, "Subscribers only. Open the panel from the AMBER app.")
        self.send(403, DENY_HTML, "text/html; charset=utf-8")
    def gate(self):
        """True = continue. Redeems ?t=TOKEN (then redirects) and blocks everyone without a subscriber session."""
        if not PANEL_SECRET: self.deny(); return False
        if self.command == "GET":
            q = parse_qs(urlsplit(self.path).query)
            if "t" in q:
                r = redeem(q["t"][0])
                if not r: self.deny(); return False
                val, age = r
                secure = "; Secure" if self.headers.get("X-Forwarded-Proto") == "https" else ""
                self.send(302, "", "text/plain", [("Location", "/"),
                    ("Set-Cookie", f"tp_sub={val}; Max-Age={age}; Path=/; HttpOnly; SameSite=Lax{secure}")])
                return False
        if self.sub_ok(): return True
        self.deny(); return False
    def body(self):
        if not self.headers.get("Content-Type", "").startswith("application/json"): return None
        try: return json.loads(self.rfile.read(min(int(self.headers.get("Content-Length", 0)), 4096)))
        except Exception: return None

    def uid(self):
        m = re.search(r"(?:^|;\s*)tp_sub=([A-Za-z0-9_.-]{20,800})", self.headers.get("Cookie", ""))
        return str(unpack(m.group(1))["d"])

    def do_GET(self):
        if not self.gate(): return
        path = self.path.split("?")[0]
        if path == "/": return self.send(200, PAGE, "text/html; charset=utf-8")
        if path == "/api/slip": return self.send(200, json.dumps({"domain": slip_domain()}))
        if path == "/api/list": return self.send(200, json.dumps(mine(self.uid())))
        self.err(404, "Not found")

    def do_POST(self):
        if not self.gate(): return
        req = self.body()
        if not isinstance(req, dict) or req.get("kind") not in ("ssh", "vless", "vmess", "trojan"):
            return self.err(400, "Bad request")
        try:
            if self.path == "/api/delete":
                delete(self.uid(), req["kind"]); return self.send(200, "{}")
            if self.path != "/api/create": return self.err(404, "Not found")
            entry, error = create(self.uid(), req["kind"], str(req.get("user", "")), str(req.get("password", "")))
            if error: return self.err(400, error)
            self.send(200, json.dumps(entry))
        except Exception as ex:
            print("[panel] failed: %r" % ex, flush=True); self.err(500, "Hindi nagawa. Subukan ulit.")

# ---------- Limit: hanggang MAX_LOGINS na sabay na SSH connection kada panel account ----------
MAX_LOGINS = int(os.environ.get("MAX_LOGINS", 4))   # 0 = off

def excess_pids(ps_text, users, limit):
    found = {}
    for ln in ps_text.splitlines():
        m = re.match(r"\s*(\d+)\s+(\d+)\s+sshd: (\S+) \[priv\]\s*$", ln)
        if m and m.group(3) in users: found.setdefault(m.group(3), []).append((int(m.group(2)), int(m.group(1))))
    # pinakaluma ang mananatili; ang sobrang bago ang puputulin
    return [pid for v in found.values() for _, pid in sorted(v, reverse=True)[limit:]]

def watch():
    while True:
        time.sleep(20)
        try:
            users = {uname(k, v) for k, v in dbload().items() if k.endswith(":ssh")}
            for pid in excess_pids(sh("ps", "-eo", "pid=,etimes=,args=").stdout, users, MAX_LOGINS): os.kill(pid, 9)
        except Exception: pass

if MAX_LOGINS: threading.Thread(target=watch, daemon=True).start()

ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
PANEL_PY
python3 -m py_compile /opt/amber-panel/panel.py || exit 1
cat > /etc/systemd/system/amber-panel.service <<EOT
[Unit]
Description=AMBER subscriber panel
After=network.target
[Service]
Environment=PORT=$PORT
Environment=SERVER_IP=$IP
EnvironmentFile=$F
ExecStart=/usr/bin/python3 /opt/amber-panel/panel.py
Restart=always
[Install]
WantedBy=multi-user.target
EOT
iptables -C INPUT -p tcp --dport $PORT -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport $PORT -j ACCEPT 2>/dev/null
systemctl daemon-reload; systemctl enable amber-panel >/dev/null 2>&1; systemctl restart amber-panel; sleep 1
systemctl is-active --quiet amber-panel && echo "Panel: http://$IP:$PORT (subscribers only)" || echo "Failed: journalctl -u amber-panel -e"
