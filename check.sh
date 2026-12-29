#!/bin/bash
# The Solidity extractor change: does one save differ from a fresh index in the same way on main as with the change?
# harness
export PART=4
case $PART in
1) PULL=3583 H=d8308ab8755b1686536fc37a456152e60d3eccef ;;
2) PULL=3584 H=0b4e22ba256dca01e76ba7b9be2ef52f3ce830ee ;;
3) PULL=3585 H=5c8d77f3f96f20df0615db625e56a7abb10c4295 ;;
4) PULL=3586 H=93751ec5275e2d7842b20c5c2f3bf3ca3e9753cd ;;
esac
export PULL
git fetch -q origin "$H" || git fetch -q origin "refs/pull/$PULL/head"
FIXED_NEW=$H
FIXED_BASE=b582ca9d85c513c6cb55cb2550a38cdfe8284db0
set -euo pipefail
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
step() { echo "== $(date '+%T') $*"; }
step "the machine, part ${PART:-1}"
nproc; grep -m1 'model name' /proc/cpuinfo; free -m | sed -n 1,2p; go version
NEW=${FIXED_NEW:-$(git rev-parse 'HEAD^')}; git fetch -q origin +refs/heads/main:refs/remotes/origin/main
BASE=${FIXED_BASE:-$(git merge-base "$NEW" origin/main)}
[ -n "${FIXED_NEW:-}" ] || [ "$BASE" != "$NEW" ] || { echo "RESULT BAD $NEW is already on main"; exit 1; }   # FIXED_NEW: one commit of main is looked at
echo "commits under test: base = $BASE, pr = $NEW"; git log --no-merges --format='  %h %s' "$BASE..$NEW" | head -40
W=$(mktemp -d /tmp/gate.XXXXXX)
git worktree add -q --detach "$W/base" "$BASE"; git worktree add -q --detach "$W/pr" "$NEW"
U=/mnt/up   # short, because the path of a socket must fit into 108 characters
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U
export UPW=$U UP_GOBIN; UP_GOBIN=$(dirname "$(command -v go)")
mkdir -p $U/t $U/bin $U/src $U/w
export KEEP=${GITHUB_WORKSPACE:-$PWD}/keep; mkdir -p "$KEEP"   # uploaded as an artifact
export UP_END=$(($(date +%s) + ${MINUTES:-170} * 60))
if declare -F patch_sources >/dev/null; then patch_sources; fi   # a gate may change both sides alike before the build
step "build both commits"
for x in "base $BASE" "pr $NEW"; do
  set -- $x; mkdir -p $U/bin/$1
  (cd $W/$1 && go build -trimpath -buildvcs=false -ldflags "-s -w -X main.version=0.64.15 -X main.commit=${2:0:9}" -o $U/bin/$1/gortex ./cmd/gortex/)
  echo "$1: built from $2, sha256 $(sha256sum < $U/bin/$1/gortex | cut -c1-16)"
done
export U NEW BASE
G="git -c user.name=t -c user.email=t@example.invalid -c gc.auto=0"
cat > $U/t/lib.py <<'END_OF_LIB'
"""Shared parts of the upgrade test: a home folder per case, a daemon that is measured, comparison of two stores.

READY means all of this in every look for HOLD seconds:
  status     `gortex daemon status` says ready and enrichment_complete, nothing is loading, rebuilding or still owed
  repos      `gortex repos --json` lists no outstanding work
  worktrees  every linked worktree has a ready view (each one is asked a question, because a view is built when it is used)
  cpu        the daemon uses less than a quarter of one processor
Not getting ready in time is a result, not an error of the test."""
import atexit, collections, hashlib, json, os, pathlib, queue, re, shutil, sqlite3, statistics, subprocess, sys, threading, time

P = pathlib.Path
Counter = collections.Counter
W = P(os.environ['UPW'])
SRC, BIN = W / 'src', W / 'bin'
END = float(os.environ['UP_END'])
GOBIN = os.environ['UP_GOBIN']
SYSPATH = '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin'
R = collections.namedtuple('R', 'rc out err s')


class Fail(Exception):
    pass


def say(*a):
    print(time.strftime('%T'), *a, flush=True)


def left():
    return END - time.time()


def mib(n):
    return round(n / 2**20, 1)


def short(r, n=300):
    return f'rc={r.rc} ' + ' / '.join((r.out + '\n' + r.err).split('\n'))[:n].strip(' /')


def show(label, d):
    print(label, ' '.join(f'{k}={json.dumps(v) if isinstance(v, (dict, list)) else v}' for k, v in d.items()), flush=True)


def path_without_go():
    """The system folders, without a go command in them"""
    if not shutil.which('go', path=SYSPATH):
        return SYSPATH
    d = W / 'nogo'
    if not d.exists():
        d.mkdir()
        for s in SYSPATH.split(':'):
            for f in (P(s).iterdir() if P(s).is_dir() else ()):
                if f.name not in ('go', 'gofmt') and not (d / f.name).exists():
                    (d / f.name).symlink_to(f)
    return str(d)


KEEP = P(os.environ.get('KEEP') or W / 'keep')
PHASE, DAEMONS = ['start'], []


def mark(label):
    """a turn starts: the daemon logs and log sizes from here on are kept under its name"""
    for d in list(DAEMONS):
        d.keep()
    PHASE[0] = re.sub(r'[^\w.-]+', '-', label)
    KEEP.mkdir(parents=True, exist_ok=True)
    with open(KEEP / 'marks.csv', 'a') as f:
        f.write(f'{time.time():.3f},{PHASE[0]}\n')


atexit.register(lambda: [d.keep() for d in list(DAEMONS)])


def quit_all():
    """stop every program of this test that still runs"""
    for p in P('/proc').iterdir():
        if p.name.isdigit():
            try:
                if os.readlink(p / 'exe').startswith(str(W)):
                    os.kill(int(p.name), 9)
            except OSError:
                pass


class Box:
    """One home folder with its own copies of the repositories"""

    def __init__(self, name, repos):
        self.d = W / name
        shutil.rmtree(self.d, ignore_errors=True)
        self.home, self.repos, self.snaps = self.d / 'home', self.d / 'repos', self.d / 'snaps'
        for p in (self.home, self.repos, self.snaps, self.d / 'tmp', self.d / 'logs'):
            p.mkdir(parents=True)
        for r in repos:
            subprocess.run(['cp', '-a', str(SRC / r), str(self.repos / r)], check=True)
        self.go, self.v, self.runs = True, None, 0
        self.path = lambda r: self.repos / r

    @property
    def store(self):
        return self.home / '.gortex/store/store.sqlite'

    @property
    def cache(self):
        return self.home / '.gortex/cache'

    def env(self, **more):
        e = {'HOME': str(self.home), 'USER': 'user', 'LOGNAME': 'user', 'LANG': 'C.UTF-8', 'SHELL': '/bin/bash', 'TERM': 'dumb', 'TMPDIR': str(self.d / 'tmp'),
             'PATH': ':'.join([str(self.home / 'bin'), GOBIN, SYSPATH] if self.go else [str(self.home / 'bin'), path_without_go()]),
             'GOMODCACHE': str(W / 'gomod'), 'GOCACHE': str(W / 'gocache'), 'GOPATH': str(W / 'gopath'), 'GOTOOLCHAIN': 'local'}
        e.update({k: str(v) for k, v in more.items()})
        return e

    def install(self, version):
        b = self.home / 'bin'
        b.mkdir(exist_ok=True)
        shutil.copy2(BIN / version / 'gortex', b / '.next')
        os.replace(b / '.next', b / 'gortex')
        self.v = version

    def run(self, argv, timeout=120, cwd=None, **more):
        t = time.time()
        n = f'{threading.get_ident()}-{time.monotonic_ns()}'
        fo, fe = self.d / f'tmp/o{n}', self.d / f'tmp/e{n}'
        try:   # files, not pipes: a daemon that a command leaves behind must not keep this waiting
            with open(fo, 'wb') as o, open(fe, 'wb') as e:
                p = subprocess.Popen(argv, cwd=cwd or self.repos, env=self.env(**more), stdin=subprocess.DEVNULL, stdout=o, stderr=e)
                try:
                    rc = p.wait(timeout)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
                    rc = -9
            txt = lambda f: f.read_text(errors='replace')
            return R(rc, txt(fo), txt(fe) + ('' if rc != -9 else f'[stopped after {timeout} s]'), round(time.time() - t, 3))
        finally:
            fo.unlink(missing_ok=True)
            fe.unlink(missing_ok=True)

    def sh(self, cmd, **k):
        return self.run(['bash', '-c', cmd], **k)

    def call(self, tool, args, repo, timeout=120):
        return self.run(['gortex', 'call', tool, '--json', json.dumps(args), '--format', 'json', '--index', str(repo), '--quiet'], timeout=timeout, cwd=repo)

    def git(self, repo, *a):
        end = time.time() + 10
        while True:   # a commit is tried again for 10 s while another program holds the index lock
            r = subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', '-c', 'gc.auto=0', *a], cwd=repo, env=self.env(), capture_output=True, text=True)
            if not (r.returncode and a[0] == 'commit' and 'index.lock' in r.stderr and time.time() < end):
                break
            say('git commit: the index is locked, trying again')
            time.sleep(.2)
        if r.returncode:
            raise Fail(f'git {" ".join(a)}: {r.stderr.strip()[:200]}')
        return r.stdout.strip()

    def keep(self, name):
        subprocess.run(['rm', '-rf', str(self.snaps / name)], check=True)
        subprocess.run(['cp', '-a', str(self.home), str(self.snaps / name)], check=True)

    def use(self, name):
        subprocess.run(['rm', '-rf', str(self.home)], check=True)
        subprocess.run(['cp', '-a', str(self.snaps / name), str(self.home)], check=True)

    def snap(self, name):
        return self.snaps / name / '.gortex/store/store.sqlite'

    def files(self):
        d = self.store.parent
        return {f.name: mib(f.stat().st_size) for f in sorted(d.iterdir()) if f.is_file()} if d.exists() else {}


class Daemon:
    def __init__(self, box, tag, args='', limit=900, trees=(), before='', **extra):
        self.b, self.tag, self.trees = box, tag, list(trees)
        box.runs += 1
        for d in [d for d in DAEMONS if d.b is box]:   # an earlier daemon of this home: what it logged last, then done with it
            d.keep()
            DAEMONS.remove(d)
        if box.cache.exists():
            for f in box.cache.glob('daemon*.log*'):   # every start gets its own log
                shutil.move(str(f), str(box.d / 'logs' / f'{box.runs - 1:02d}-{f.name}'))
        self.pid, self.quit, self.peak, self.series, self.status, self.why, self.ready, self.m = None, False, Counter(), [], {}, {}, {}, {}
        self.t0 = time.time()
        self.seen, self.keeping, self.sized = {}, threading.Lock(), 0
        DAEMONS.append(self)
        self.older, self.frames, self.copied, self.salts = 0, 0, 0, None
        self.th = threading.Thread(target=self.sample, daemon=True)
        self.th.start()
        self.r = box.sh(f'{before}gortex daemon start --detach {args}'.strip(), timeout=limit, **extra)
        self.up = self.at()
        while not self.r.rc and not self.pid and self.at() < self.up + 5:
            self.pid = self.pid or self.find()
            time.sleep(.05)

    def at(self):
        return round(time.time() - self.t0, 2)

    def find(self):
        home = f'HOME={self.b.home}'.encode()
        for p in P('/proc').iterdir():
            if p.name.isdigit():
                try:
                    c = (p / 'cmdline').read_bytes().split(b'\0')
                    if len(c) > 2 and c[0].endswith(b'gortex') and c[1:3] == [b'daemon', b'start']:
                        e = (p / 'environ').read_bytes().split(b'\0')
                        if home in e and b'GORTEX_DAEMON_CHILD=1' in e:
                            return int(p.name)
                except OSError:
                    pass

    def children(self):
        kids = collections.defaultdict(list)
        for p in P('/proc').iterdir():
            if p.name.isdigit():
                try:
                    kids[int((p / 'stat').read_text().rsplit(')', 1)[1].split()[1])].append(int(p.name))
                except (OSError, ValueError, IndexError):
                    pass
        out, todo = [], [self.pid]
        while todo:
            for k in kids.get(todo.pop(), ()):
                out.append(k)
                todo.append(k)
        return out

    def keep(self, size=None):
        """appends what the daemon logs gained since the last look to the files of this turn, and at most one line of sizes a second"""
        with self.keeping:
            try:
                out = KEEP / self.b.d.name
                out.mkdir(parents=True, exist_ok=True)
                if size and time.time() - self.sized >= 1:
                    self.sized = time.time()
                    new = not (out / 'wal.csv').exists()
                    with open(out / 'wal.csv', 'a') as f:
                        f.write(('epoch,turn,wal_bytes,store_bytes\n' if new else '') + f'{self.sized:.3f},{PHASE[0]},{size[0]},{size[1]}\n')
                for f in self.b.cache.glob('daemon*.log*'):
                    if f.name.endswith('.gz'):
                        continue
                    st = f.stat()
                    at = self.seen.get(st.st_ino, 0)
                    at = 0 if st.st_size < at else at
                    if st.st_size > at:
                        with open(f, 'rb') as src:
                            src.seek(at)
                            data = src.read(st.st_size - at)
                        with open(out / f'{PHASE[0]}.{"daemon.stderr" if "stderr" in f.name else "daemon"}.log', 'ab') as dst:
                            dst.write(data)
                        self.seen[st.st_ino] = at + len(data)
            except OSError:
                pass

    def sample(self):
        n = 0
        while not self.quit:
            try:
                now = Counter()
                try:
                    for f in os.scandir(self.b.store.parent):
                        k = 'wal' if f.name == 'store.sqlite-wal' else 'store' if f.name == 'store.sqlite' else 'backup' if '.backup' in f.name else 'other'
                        now[k] += f.stat().st_size
                except OSError:
                    pass
                now['disk'] = sum(now.values())
                if time.time() - self.sized >= 1:
                    self.keep((now['wal'], now['store']))
                if self.pid is None and n % 2 == 0:
                    self.pid = self.find()
                if self.pid:
                    s = dict(re.findall(r'^(VmHWM|VmRSS|RssAnon):\s+(\d+)', P(f'/proc/{self.pid}/status').read_text(), re.M))
                    now['rss_top'], now['anon'] = int(s.get('VmHWM', 0)) * 1024, int(s.get('RssAnon', 0)) * 1024
                    if n % 10 == 0:
                        for k in self.children():
                            try:
                                now['helpers'] += int(re.search(r'^VmRSS:\s+(\d+)', P(f'/proc/{k}/status').read_text(), re.M)[1]) * 1024
                            except (OSError, TypeError):
                                pass
                for k, v in now.items():
                    self.peak[k] = max(self.peak[k], v)
                self.series.append((self.at(), now['wal'], now['store'], now['disk']))
                # The head of the log's index, there twice: the frames in the log, which begin again at 0 with other salts, and how many of them are copied into the store.
                h = open(f'{self.b.store}-shm', 'rb').read(100)
                if h[:48] == h[48:96]:
                    if h[32:40] != self.salts:
                        self.older, self.salts = self.older + self.frames, h[32:40]
                    self.frames, self.copied = int.from_bytes(h[16:20], 'little'), int.from_bytes(h[96:100], 'little')
            except Exception:
                pass
            n += 1
            time.sleep(.1)

    def alive(self):
        return self.pid is not None and P(f'/proc/{self.pid}').exists()

    def cpu(self):
        try:
            f = P(f'/proc/{self.pid}/stat').read_text().rsplit(')', 1)[1].split()
            return sum(map(int, f[11:15])) / os.sysconf('SC_CLK_TCK')
        except (OSError, IndexError):
            return 0

    def first_answers(self, wanted, limit=600):
        """{repository: seconds until the first right answer}, and what was said before"""
        got, said = {}, {}
        while len(got) < len(wanted) and self.at() < limit and self.alive():
            for repo, sym in wanted.items():
                if repo not in got:
                    r = self.b.call('search_symbols', {'query': sym}, self.b.path(repo), timeout=60)
                    if r.rc == 0 and f'::{sym}' in r.out:
                        got[repo] = self.at()
                    else:
                        said.setdefault(re.sub(r'[0-9.]+', 'N', (r.err or r.out).strip().replace('\n', ' '))[:230], self.at())
            time.sleep(.2)
        return got, said

    def why_not(self):
        why = {'status': [], 'repos': [], 'worktrees': []}
        r = self.b.sh('gortex daemon status --format json', timeout=60)
        try:
            s = self.status = json.loads(r.out)
        except ValueError:
            why['status'].append('no answer: ' + short(r, 160))
            s = {}
        if s:
            why['status'] += [f'{k}=false' for k in ('ready', 'enrichment_complete') if not s.get(k)]
            if s.get('warmup_incomplete'):
                why['status'].append('incomplete: ' + str(s.get('warmup_incomplete_reason'))[:100])
            if (s.get('enrichment') or {}).get('running'):
                why['status'].append('checking: ' + json.dumps(s['enrichment'])[:140])

        def walk(o, path, into):
            if isinstance(o, dict):
                for k, v in o.items():
                    if v and k in ('relations_pending', 'loading', 'rebuild_phase', 'restamp_state', 'work_outstanding'):
                        into.append(f'{path}.{k}={json.dumps(v)[:140]}')
                    walk(v, f'{path}.{k}', into)
            elif isinstance(o, list):
                for i, v in enumerate(o):
                    walk(v, f'{path}[{i}]', into)
        walk(s, 'status', why['status'])
        r = self.b.sh('gortex repos --json', timeout=60)
        try:
            walk(json.loads(r.out), 'repos', why['repos'])
        except ValueError:
            why['repos'].append('no answer: ' + short(r, 160))
        for tree, main, sym in self.trees:
            r = self.b.run(['gortex', 'repos', 'explain-view', str(tree), '--index', str(main)], timeout=60)
            if 'ready=true' not in r.out:
                q = self.b.call('search_symbols', {'query': sym}, tree, 60)
                why['worktrees'].append(f'{tree.name}: {short(r, 200)} | asked: {short(q, 120)}')
        return why

    def settle(self, name, limit=900, hold=15):
        start, okay, used, wall, parts = time.time(), None, self.cpu(), time.time(), {}
        limit = min(limit, max(45, left() - 90))
        while time.time() - start < limit:
            if not self.alive():
                self.pid = self.pid if self.pid and P(f'/proc/{self.pid}').exists() else self.find()
                if not self.pid:
                    say(name, 'THE DAEMON IS GONE', self.at())
                    return {'gone_at': self.at()}
            time.sleep(2.5)
            why, now, t = self.why_not(), self.cpu(), time.time()
            busy = (now - used) / (t - wall)
            used, wall = now, t
            why['cpu'] = [f'{busy:.0%}'] if busy > .25 else []
            for k, v in why.items():
                if v:
                    parts.pop(k, None)
                    self.why = why
                else:
                    parts.setdefault(k, round(t - self.t0, 1))
            if any(why.values()):
                okay = None
            else:
                okay = okay or t
                if t - okay >= hold:
                    return {'ready_at': round(okay - self.t0, 1), 'waited': round(okay - start, 1), 'parts': parts}
        say(name, 'NOT READY IN TIME', json.dumps({k: v[:4] for k, v in why.items() if v})[:900])
        return {'not_ready_within': round(limit), 'parts': parts, 'still': {k: v[:2] for k, v in why.items() if v}}

    def events(self):
        """[(seconds, message, fields)] of this start"""
        out = []
        for f in sorted(self.b.cache.glob('daemon*.log*')) if self.b.cache.exists() else ():
            for l in f.read_text(errors='replace').splitlines():
                if l.startswith('{'):
                    try:
                        j = json.loads(l)
                        out.append((round(float(j.get('ts', 0)) - self.t0, 2), j.get('msg', ''), j))
                    except ValueError:
                        pass
        return sorted(out, key=lambda x: x[0])

    def timeline(self):
        t = {'start_returned': self.up}
        for s, m, j in self.events():
            if m == 'daemon: backed up the store before its schema upgrade':
                t['backup_took'] = j.get('elapsed')
            elif m == 'daemon: upgrading the store schema without a backup':
                t['no_backup'] = j.get('reason')
            elif m == 'daemon: schema migration complete':
                t.setdefault('schema_steps', {})[str(j.get('version'))] = j.get('elapsed')
                t['schema_done_at'] = s
            elif m == 'daemon: graph queryable':
                t['queryable_at'] = s
            elif m == 'daemon: enrichment complete':
                t['start_work_done_at'] = s
            elif m == 'daemon: reconciled repo from snapshot':
                t.setdefault('reread', {})[j.get('prefix', '?')] = [j.get('route'), j.get('stale_files_reindexed'), round(float(j.get('elapsed') or 0), 1)]
            elif m == 'semantic enrichment starting' and j.get('provider') == 'go-types':
                t.setdefault('go_check', []).append([j.get('repo'), s])
            elif m == 'semantic enrichment complete' and j.get('provider') == 'go-types' and t.get('go_check'):
                t['go_check'][-1] += [s, {k: j.get(k) for k in ('confirmed', 'added', 'partial', 'degraded') if j.get(k)}]
        return t

    def wal_until(self, t):
        return mib(max([w for a, w, *_ in self.series if a <= t] or [0]))

    def log(self, pattern, n=12, width=330):
        hit = [(s, m, j) for s, m, j in self.events() if re.search(pattern, m + ' ' + json.dumps(j), re.I)]
        for s, m, j in hit[:n]:
            say(f'   log {s:8.2f}', m, json.dumps({k: v for k, v in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'stacktrace')})[:width])
        return hit

    def stop(self, kill=False):
        if kill and self.pid:
            os.kill(self.pid, 9)
        t = time.time()
        r = self.b.sh('gortex daemon stop', timeout=300) if not kill else R(0, '', '', 0)
        while self.alive() and time.time() - t < 320:
            time.sleep(.1)
        if self.alive():
            say(self.tag, 'did not stop in time, stopped by force:', short(r))
            os.kill(self.pid, 9)
            time.sleep(1)
        self.quit = True
        self.th.join(5)
        self.keep()
        self.took_stop = round(time.time() - t, 1)
        return r

    def sizes(self):
        return {'peak_log_MiB': mib(self.peak['wal']), 'peak_disk_MiB': mib(self.peak['disk']), 'peak_memory_MiB': mib(self.peak['rss_top']),
                'peak_own_memory_MiB': mib(self.peak['anon']), 'peak_helpers_MiB': mib(self.peak['helpers']), 'files_after_MiB': self.b.files()}


# ---- reading a store -------------------------------------------------------------------------------------------------
# Only tables that say which layers and contract records there are. The links are not read, so their layout does not matter.

def ro(path):
    return sqlite3.connect(f'{P(path).resolve().as_uri()}?mode=ro', uri=True, timeout=20)


def one(path, sql, *a):
    c = ro(path)
    try:
        return c.execute(sql, a).fetchall()
    finally:
        c.close()

class Mcp:
    """A small MCP client over `gortex mcp`"""

    def __init__(self, box, client, cwd, **extra):
        self.err = open(box.d / 'tmp' / f'mcp-{time.monotonic_ns()}.err', 'w+')
        self.p = subprocess.Popen(['bash', '-c', 'gortex mcp; exit $?'], cwd=cwd, env=box.env(**extra), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, text=True, bufsize=1)
        self.n, self.waiting, self.lock = 0, {}, threading.Lock()
        threading.Thread(target=self.read, daemon=True).start()
        self.hello = self.ask('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': client, 'version': '1.0'}})
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def read(self):
        """hands every answer to the call that waits for its id, so that several threads can use one client"""
        for line in self.p.stdout:
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if isinstance(m, dict) and 'method' not in m and (q := self.waiting.get(m.get('id'))):
                q.put(m)

    def send(self, o):
        with self.lock:
            self.p.stdin.write(json.dumps(o) + '\n')
            self.p.stdin.flush()

    def wait(self, q, timeout=90):
        end = time.time() + timeout
        while time.time() < end:
            try:
                return q.get(timeout=1)
            except queue.Empty:
                if self.p.poll() is not None:
                    break
        return {'error': {'message': 'no answer in time', 'exit': self.p.poll()}}

    def ask(self, method, params, timeout=90):
        q = queue.Queue()
        with self.lock:
            self.n += 1
            n = self.n
            self.waiting[n] = q
        try:
            self.send({'jsonrpc': '2.0', 'id': n, 'method': method, 'params': params})
            return self.wait(q, timeout)
        finally:
            del self.waiting[n]

    def tool(self, name, args, timeout=90):
        """(is it an error, text)"""
        m = self.ask('tools/call', {'name': name, 'arguments': args}, timeout)
        if 'error' in m:
            return True, json.dumps(m['error'])
        r = m.get('result', {})
        t = '\n'.join(c.get('text', '') for c in r.get('content', []) if c.get('type') == 'text')
        return bool(r.get('isError')), t or json.dumps(r.get('structuredContent', r))

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(10)
        except Exception:
            self.p.kill()
        self.err.seek(0)
        return self.err.read()

def status(b):
    r = b.sh('gortex daemon status --format json', timeout=60)
    try:
        return json.loads(r.out)
    except ValueError:
        return {}


def records(path):
    """{repository: {version: number}} of the main copy"""
    out = collections.defaultdict(dict)
    for r, v, n in one(path, 'SELECT repo_prefix, version, count(*) FROM generation_contract_boundary_receipt WHERE view_gen = 0 GROUP BY 1, 2'):
        out[r][v.rsplit('-', 1)[-1]] = n
    return dict(out)


def quiet(b, d, limit, hold=15):
    """seconds until the start work is done and less than a quarter of one processor is used"""
    start, okay, used, wall, s, busy = time.time(), None, d.cpu(), time.time(), {}, 0
    while time.time() - start < limit:
        time.sleep(2.5)
        if not d.alive():
            raise Fail(f'{d.tag}: the daemon is gone')
        s, now, t = status(b), d.cpu(), time.time()
        busy = (now - used) / (t - wall)
        used, wall = now, t
        if s.get('ready') and s.get('enrichment_complete') and busy < .25:
            okay = okay or t
            if t - okay >= hold:
                return round(okay - d.t0, 1)
        else:
            okay = None
    raise Fail(f'{d.tag}: not quiet after {limit} s: ready={s.get("ready")} start work done={s.get("enrichment_complete")} processors in use={busy:.2f}')


def outstanding(b):
    """rows of the store's list of work that is still owed; [] also when a version has no such table"""
    try:
        return one(b.store, 'SELECT repo_prefix, kind, passes FROM repo_work_outstanding')
    except sqlite3.OperationalError as e:
        if 'no such table' in str(e):
            return []
        raise


def settled(b, d, limit, hold=15):
    """quiet() and no work owed: an index timing stops only here. Returns the seconds as quiet() does, of the last quiet stretch"""
    end = time.time() + limit
    while True:
        at = quiet(b, d, max(1, end - time.time()), hold)
        rows = outstanding(b)
        if not rows:
            return at
        if time.time() > end:
            raise Fail(f'{d.tag}: work still owed after {limit} s: {rows[:5]}')
        say(f'{d.tag}: quiet, but work is still owed: {rows[:5]}')
        time.sleep(2.5)


def link_kinds(b, label):
    """the stored links by kind, printed as a result line and added to keep/link-kinds.tsv; every index timing calls it for both sides"""
    rows = dict(one(b.store, 'SELECT kind, count(*) FROM edges WHERE view_gen = 0 GROUP BY kind ORDER BY 2 DESC, 1'))
    print(f'RESULT {label}, links by kind (recorded): {json.dumps(rows)}', flush=True)
    KEEP.mkdir(parents=True, exist_ok=True)
    with open(KEEP / 'link-kinds.tsv', 'a') as f:
        f.write(''.join(f'{label}\t{k}\t{n}\n' for k, n in rows.items()))
    return rows


# ---- saves -----------------------------------------------------------------------------------------------------------
def rest(d, limit=600, hold=10):
    """waits until the daemon uses almost no processor for `hold` seconds"""
    start, calm, used = time.time(), 0, d.cpu()
    while time.time() - start < limit:
        time.sleep(1)
        now = d.cpu()
        calm = calm + 1 if now - used < .15 else 0
        used = now
        if calm >= hold:
            return True
    return False


def disk_bytes(d):
    try:
        return int(re.search(r'^write_bytes: (\d+)', P(f'/proc/{d.pid}/io').read_text(), re.M)[1])
    except (OSError, TypeError):
        return 0


def save_phase(d, m, path, make, seen, start, n, pause):
    """n saves of one line, make(v) is the line; seen(v) asks the tools until they show it. Times in seconds, per save."""
    rest(d)
    c0, w0, acks, backs, bad = d.cpu(), disk_bytes(d), [], [], []
    for v in range(start, start + n):
        t = time.time()
        err, text = m.tool('edit_file', {'path': str(path), 'old_string': make(v), 'new_string': make(v + 1)}, 180)
        ack = time.time() - t
        if err:
            bad.append(text[:300])
            break
        back = None
        while time.time() - t < 60:
            if seen(v + 1):
                back = time.time() - t
                break
            time.sleep(.02)
        acks.append(ack)
        if back is None:
            bad.append(f'save {v} was never read back')
            break
        backs.append(back)
        time.sleep(pause)
    calm = rest(d)
    k = max(1, len(acks))
    return {'saves': len(acks), 'answered_s': round(statistics.median(acks), 4) if acks else 0, 'read_back_s': round(statistics.median(backs), 4) if backs else 0,
            'processor_s_per_save': round((d.cpu() - c0) / k, 4), 'written_mib_per_save': round((disk_bytes(d) - w0) / k / 2**20, 4), 'came_to_rest': calm, 'bad': bad}


def track(b, repo, timeout=2400):
    for _ in range(60):
        r = b.sh(f'gortex track {b.path(repo)}', timeout=timeout)
        if r.rc == 0 or 'retry' not in r.out + r.err:
            break
        time.sleep(2)
    if r.rc:
        raise Fail(f'track {repo} failed: ' + short(r, 600))


def wait_for(m, tool, args, sign, limit=300):
    t, text = time.time(), ''
    while time.time() - t < limit:
        err, text = m.tool(tool, args, 90)
        if not err and sign in text:
            return text
        time.sleep(1)
    raise Fail(f'{tool} never showed {sign}: {text[:300]}')
END_OF_LIB
cat > "$W/judge.py" <<'END_OF_JUDGE'
"""The rule, fixed before the run: the median of the PR turns at most 1.10 times the median of the base turns. Above it: FAIL if every PR turn is above
every base turn, otherwise NOT DECIDED. A wait whose two medians are below 50 ms fails only if it is also at least 10 ms slower; above 1.10 but less is REPORTED."""
import statistics, sys

VERDICTS = []


def judge(name, base, pr, unit, wait=False, room=0.0):
    a, b = statistics.median(base), statistics.median(pr)
    f = b / a if a else (1.0 if not b else float('inf'))
    over = f > 1.10 and b - a > room
    if wait and a < .05 and b < .05 and over and round(b - a, 4) < .010:
        word = 'REPORTED'
    elif not over:
        word = 'PASS'
    else:
        word = 'FAIL' if min(pr) > max(base) else 'NOT DECIDED'
    VERDICTS.append(word)
    print(f'RESULT {name}: {word}, base {a:.6g} -> pr {b:.6g} {unit}, factor {f:.3f}, at most 1.10; turn by turn base {base}, pr {pr}', flush=True)


def wrong(name, text):
    VERDICTS.append('FAIL')
    print(f'RESULT {name}: FAIL, {text}', flush=True)


def end(extra_ok=True):
    word = 'FAIL' if 'FAIL' in VERDICTS else 'NOT DECIDED' if 'NOT DECIDED' in VERDICTS or not VERDICTS else 'PASS'
    print(f'RESULT overall: {word}, {len(VERDICTS)} lines, {VERDICTS.count("PASS")} pass, {VERDICTS.count("REPORTED")} reported', flush=True)
    sys.exit(0 if word == 'PASS' else 1)
END_OF_JUDGE
step "the projects of pull request $PULL"
get() {   # get <name> <owner/repository> <tag> <commit>
  git clone -q --depth 1 --branch "$3" "https://github.com/$2" $U/w/$1
  [ "$(git -C $U/w/$1 rev-parse HEAD)" = "$4" ] || { echo "RESULT BAD $1 is not at the pinned commit"; exit 1; }
  mkdir -p $U/src/$1; git -C $U/w/$1 archive HEAD | tar -x -C $U/src/$1
  (cd $U/src/$1 && git init -q -b main && $G add -A -f && $G commit -qm "a copy")
  rm -rf $U/w/$1
  echo "$1: $2 $3 $4, $(git -C $U/src/$1 ls-files | wc -l) files"
}
case $PULL in
3583) get nim nim-lang/Nim v2.4.4 fb70e19b9ad56e973408e95ddbf90eced9c41ce9 ;;
3584) get nextflow nextflow-io/nextflow v26.10.9 fb7c51b244ce97c98dff2d1d7327a9aa3e01abba ;;
3585) get pandoc jgm/pandoc 3.15 b9c90f7a582ebfc4ae4b5b8a9bd10c6e1ed92ab9 ;;
3586) get oz OpenZeppelin/openzeppelin-contracts v5.7.0 cab19933c33c2ad1d4c7a84864a3601dddfd16f3 ;;
esac
case $PULL in 3584|3585)
  get cowboy ninenines/cowboy 2.23.0 58363252df392d3b24fd680c01fd2994828a599f
  get paket fsprojects/Paket 12.0.3 f79381a434b0d116a125312b2a30d381fc419f91
  get shards crystal-lang/shards v0.20.0 b2b98ca36ce1c7935935dddb9afbca0179ae5930
  get zls zigtools/zls 0.17.1 7ca5d2f35aeb996c7ced24213145bdffa48dd2f1
  get odin odin-lang/Odin dev-2026-12a 0cb00f88951f916d16aa08739f4550b7a975e555 ;;
esac
step "the measurement"
cat > $U/t/main.py <<'END_OF_PY'
import collections, json, os, pathlib, re, shutil, subprocess, sys
sys.path.insert(0, os.environ['U'] + '/t')
from lib import *

PULL = int(os.environ['PULL'])
KEEP = pathlib.Path(os.environ['KEEP'])
MAIN = {3583: 'nim', 3584: 'nextflow', 3585: 'pandoc', 3586: 'oz'}[PULL]
EXT = {'nim': ('.nim', '.nims', '.nimble'), 'nextflow': ('.groovy', '.gradle', '.nf'), 'pandoc': ('.hs', '.lhs'), 'oz': ('.sol',),
       'cowboy': ('.erl', '.hrl'), 'paket': ('.fs', '.fsi', '.fsx'), 'shards': ('.cr',), 'zls': ('.zig',), 'odin': ('.odin',)}
VERDICTS = []


def verdict(name, ok, text):
    VERDICTS.append('PASS' if ok else 'FAIL')
    print(f'RESULT {PULL}, {name}: {"PASS" if ok else "FAIL"}, {text}', flush=True)


def recorded(name, text):
    print(f'RESULT {PULL}, {name} (recorded): {text}', flush=True)


def read(box):
    store = box.store
    nodes = one(store, "SELECT id, kind, name, file_path, start_line, end_line, language FROM nodes WHERE view_gen = 0")
    edges = one(store, "SELECT from_id, kind, to_id, file_path, line FROM edges_text WHERE view_gen = 0")
    return nodes, edges


def index(name, side, src=None, tag=''):
    box = Box(f'{name}-{side}{tag}', [])
    (box.home / '.gortex').mkdir()
    subprocess.run(['cp', '-a', str(src or SRC / name), str(box.repos / name)], check=True)
    box.go = False
    box.install(side)
    d = Daemon(box, side)
    if d.r.rc:
        raise Fail(f'{side} did not start: ' + short(d.r, 600))
    track(box, name)
    say(f'{name} {side}{tag}: quiet after', quiet(box, d, 1500, 15), 's')
    return box, d


def links(edges):
    return collections.Counter((e[0], e[1], e[2]) for e in edges)


def symbols(nodes, ext):
    return collections.Counter((n[0], n[1], n[2], n[4], n[5]) for n in nodes if (n[3] or '').endswith(ext))


def source(name, path, line, n=1):
    rel = path[len(name) + 1:] if path.startswith(name + '/') else path
    try:
        got = (SRC / name / rel).read_text(errors='replace').split('\n')
    except OSError as e:
        return f'(not read: {e})'
    return ' / '.join(x.strip() for x in got[max(line - 1, 0):max(line - 1, 0) + n])[:240]


def spread(items, k):
    items = sorted(items)
    if len(items) <= k:
        return items
    return [items[i * len(items) // k] for i in range(k)]


def sample(title, rows):
    out = [f'== {title}: {len(rows)}'] + rows
    with open(KEEP / f'sample-{PULL}.txt', 'a') as f:
        f.write('\n'.join(out) + '\n')
    for r in out:
        print('SAMPLE', r, flush=True)


def callee(to):
    return to.split('::')[-1].split('.')[-1]


# ---- the project named in the pull request --------------------------------------------------------------------------------
base_box, d = index(MAIN, 'base')
d.stop()
pr_box, pr_d = index(MAIN, 'pr')
bn, be = read(base_box)
pn, pe = read(pr_box)
ext = EXT[MAIN]
recorded('index', f'main {len(bn)} nodes {len(be)} edges, change {len(pn)} nodes {len(pe)} edges')
changed_file = None

if PULL == 3583:
    def imports(edges):
        return [e for e in edges if e[1] == 'imports' and (e[3] or '').endswith(ext)]
    bi, pi = imports(be), imports(pe)
    bs, ps = [e for e in bi if e[2].endswith('/')], [e for e in pi if e[2].endswith('/')]
    recorded('import links', f'main {len(bi)}, change {len(pi)}; ending in "/": main {len(bs)}, change {len(ps)}; different targets: main {len({e[2] for e in bi})}, change {len({e[2] for e in pi})}')
    B, P = {(e[0], e[2], e[4]) for e in bi}, {(e[0], e[2], e[4]) for e in pi}
    added, removed = P - B, B - P
    recorded('changed import links', f'{len(added)} only with the change, {len(removed)} only on main')
    rows = []
    for sign, items, k in (('+', added, 16), ('-', removed, 4)):
        for f, to, line in spread(items, k):
            rows.append(f'{sign} {f}:{line} -> {to} | {source(MAIN, f.split("::")[0], line or 1, 4)}')
    sample('changed import links', rows)
    changed_file = sorted(added)[0][0].split('::')[0] if added else None
    APPEND = '\nimport std/[sequtils, algorithm]\n'
elif PULL in (3584, 3585):
    lang = 'groovy' if PULL == 3584 else 'haskell'
    def funcs(nodes):
        return [n for n in nodes if n[1] in ('function', 'method') and n[6] == lang]
    bf, pf = funcs(bn), funcs(pn)
    if PULL == 3584:
        recorded('function names', f'distinct: main {len({n[2] for n in bf})}, change {len({n[2] for n in pf})}; symbols: main {len(bf)}, change {len(pf)}; named Override: main {sum(n[2] == "Override" for n in bf)}, change {sum(n[2] == "Override" for n in pf)}')
    else:
        for w in ('Text', 'Int'):
            recorded(f'functions named {w}', f'main {sum(n[2] == w for n in bf)}, change {sum(n[2] == w for n in pf)}')
        recorded('functions', f'distinct names: main {len({n[2] for n in bf})}, change {len({n[2] for n in pf})}; symbols: main {len(bf)}, change {len(pf)}')
    B, P = {(n[3], n[2], n[4]) for n in bf}, {(n[3], n[2], n[4]) for n in pf}
    added, removed = P - B, B - P
    recorded('changed symbols', f'{len(added)} only with the change, {len(removed)} only on main')
    rows = []
    ka = 14 if PULL == 3584 else max(0, 20 - min(16, len(removed)))
    for sign, items, k in (('+', added, ka), ('-', removed, 20 - ka)):
        for f, name, line in spread(items, k):
            rows.append(f'{sign} {f}:{line} {name} | {source(MAIN, f, line, 3)}')
    sample('changed symbols', rows)
    if PULL == 3584:
        left = [n for n in pf if n[2] == 'Override']
        sample('still named Override with the change', [f'= {n[3]}:{n[4]} | {source(MAIN, n[3], n[4], 3)}' for n in spread([tuple(x) for x in left], 6)])
    else:
        for w in ('Text', 'Int'):
            left = [n for n in pf if n[2] == w]
            sample(f'still named {w} with the change', [f'= {n[3]}:{n[4]} | {source(MAIN, n[3], n[4], 2)}' for n in spread([tuple(x) for x in left], 4)])
    changed_file = sorted(added or removed)[0][0] if (added or removed) else None
    APPEND = '\nclass ZzGate {\n    List<String> zzGateNames() {\n        return []\n    }\n\n    void zzGateThrows() throws Exception {\n    }\n}\n' if PULL == 3584 else '\nzzGate :: Int -> Int\nzzGate n = n + (1 :: Int)\n'
else:
    def calls(edges):
        return collections.Counter((e[0], e[2], e[4]) for e in edges if e[1] == 'calls' and (e[3] or '').endswith(ext))
    bc, pc = calls(be), calls(pe)
    words = ('returns', 'override', 'catch', 'type')
    for label, c in (('main', bc), ('change', pc)):
        by = collections.Counter()
        for (f, to, line), k in c.items():
            by[callee(to)] += k
        recorded(f'calls, {label}', f'{sum(c.values())} in all; ' + ', '.join(f'{w} {by[w]}' for w in words) + '; most called: ' + ', '.join(f'{n} {k}' for n, k in by.most_common(12)))
    removed, added = bc - pc, pc - bc
    other = [(k, v) for k, v in removed.items() if callee(k[1]) not in words]
    recorded('changed calls', f'{sum(removed.values())} dropped, {sum(added.values())} new; dropped under another name than the four words: {sum(v for _, v in other)}')
    rows, member = [], []
    for f, to, line in removed:
        w = callee(to)
        text = source(MAIN, f.split('::')[0], line or 1, 1)
        if w in words and re.search(r'\.\s*' + w + r'\s*\(', text):
            member.append(f'{f}:{line} -> {to} | {text}')
    for f, to, line in spread(removed, 20):
        rows.append(f'- {f}:{line} -> {to} | {source(MAIN, f.split("::")[0], line or 1, 1)}')
    sample('dropped calls', rows)
    sample('dropped calls on a line with a member call of the same word (.type( and so on)', member[:40])
    sample('dropped calls under another name', [f'- {f}:{line} -> {to} | {source(MAIN, f.split("::")[0], line or 1, 1)}' for (f, to, line), _ in other[:20]])
    sample('new calls', [f'+ {f}:{line} -> {to} | {source(MAIN, f.split("::")[0], line or 1, 1)}' for f, to, line in spread(added, 10)])
    declared = subprocess.run(['grep', '-rnE', r'function[[:space:]]+(returns|override|catch|type)[[:space:]]*\(', str(SRC / MAIN), '--include=*.sol'], capture_output=True, text=True).stdout.strip()
    verdict('no real function is named type, override, returns or catch', not declared, f'declarations found: {declared[:600] or "none"}; dropped lines with a member call of such a word: {len(member)}')
    changed_file = sorted(removed)[0][0].split('::')[0] if removed else None
    APPEND = '\ncontract ZzGate {\n    function zzGate(uint256 a) public pure returns (uint256) {\n        return type(uint256).max - a;\n    }\n}\n'

# ---- one save against a fresh index, on main and with the change -----------------------------------------------------------
pr_d.stop()
rel = changed_file[len(MAIN) + 1:] if changed_file.startswith(MAIN + '/') else changed_file
differs = {}
for side, label in (('base', 'main'), ('pr', 'change')):
    box, d = index(MAIN, side, tag='-save')
    path = box.repos / MAIN / rel
    say(label, 'the save: appending to', rel)
    m = Mcp(box, 'gate-test', box.repos / MAIN, GORTEX_TOOLS='full')
    err, text = m.tool('write_file', {'path': str(path), 'content': path.read_text(errors='surrogateescape') + APPEND, 'allow_parse_errors': True}, 300)
    if err:
        raise Fail('the save failed: ' + text[:600])
    time.sleep(5)
    say('quiet again after', quiet(box, d, 900, 15), 's')
    m.close()
    d.stop()
    sn, se = read(box)
    say('the file on disk ends with what was saved:', path.read_text(errors='replace').endswith(APPEND))
    fresh_box, fd = index(MAIN, side, src=box.repos / MAIN, tag='-fresh')
    fd.stop()
    fn, fe = read(fresh_box)
    a, b = links(se), links(fe)
    missing, extra = b - a, a - b
    differs[side] = (missing, extra, symbols(sn, ext) - symbols(fn, ext), symbols(fn, ext) - symbols(sn, ext))
    zz = sum(1 for n in sn if 'zzGate' in n[2] or 'ZzGate' in n[2])
    recorded(f'{label}: after the save against a fresh index', f'{sum(a.values())} links after the save, {sum(b.values())} fresh; missing {sum(missing.values())}, extra {sum(extra.values())}; symbols of the appended text {zz}; {[list(x) for x in list(missing)[:2]]} {[list(x) for x in list(extra)[:2]]}')
    with open(KEEP / f'differs-{label}.txt', 'w') as f:
        for kind, c in (('missing', missing), ('extra', extra)):
            f.write(''.join(f'{kind}\t{x[0]}\t{x[1]}\t{x[2]}\t{n}\n' for x, n in sorted(c.items())))
mb, mp = differs['base'], differs['pr']
new_missing, new_extra = mp[0] - mb[0], mp[1] - mb[1]
verdict('after the save the links differ from a fresh index in no way that main does not', not new_missing and not new_extra,
        f'main missing {sum(mb[0].values())} extra {sum(mb[1].values())}, change missing {sum(mp[0].values())} extra {sum(mp[1].values())}; only with the change: missing {sum(new_missing.values())}, extra {sum(new_extra.values())} {[list(x) for x in list(new_missing)[:3]]} {[list(x) for x in list(new_extra)[:3]]}')
verdict('after the save the symbols equal a fresh index', not mp[2] and not mp[3], f'only after the save {sum(mp[2].values())}, only fresh {sum(mp[3].values())}')

# ---- other languages of the shared walker (the two changes that touch it) ---------------------------------------------------
if PULL in (3584, 3585):
    for name in ('cowboy', 'paket', 'shards', 'zls', 'odin'):
        got = {}
        for side in ('base', 'pr'):
            box, d = index(name, side)
            d.stop()
            nodes, edges = read(box)
            got[side] = (symbols(nodes, EXT[name]), links([e for e in edges if (e[3] or '').endswith(EXT[name])]))
        (bs_, bl), (ps_, pl) = got['base'], got['pr']
        n = sum(bs_.values())
        verdict(f'{name}: same symbols as main', bs_ == ps_ and n > 0, f'main {n} symbols, change {sum(ps_.values())}; only main {list(bs_ - ps_)[:3]}; only change {list(ps_ - bs_)[:3]}')
        recorded(f'{name}: links of these files', f'main {sum(bl.values())}, change {sum(pl.values())}, only main {sum((bl - pl).values())}, only change {sum((pl - bl).values())}')

word = 'FAIL' if 'FAIL' in VERDICTS else 'PASS' if VERDICTS else 'NOT DECIDED'
print(f'RESULT overall: {word}, {len(VERDICTS)} lines, {VERDICTS.count("PASS")} pass, 0 reported', flush=True)
sys.exit(0 if word == 'PASS' else 1)
END_OF_PY
python3 $U/t/main.py
