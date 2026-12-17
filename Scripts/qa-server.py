#!/usr/bin/env python3
"""Deterministic local API/playlists/media for manual app QA; binds only to loopback."""
import argparse
import json
import math
import struct
import pathlib
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

root = pathlib.Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--port', type=int, default=8765)
parser.add_argument('--media', type=pathlib.Path, default=root/'build/player-test.mp4')
args = parser.parse_args()
base = f'http://127.0.0.1:{args.port}'
lock = threading.Lock()
counts = {}
reports = []

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *values):
        print(fmt % values, flush=True)

    def send(self, body, status=200, mime='application/json'):
        if isinstance(body, (dict, list)): body = json.dumps(body, ensure_ascii=False).encode()
        if isinstance(body, str): body = body.encode()
        self.send_response(status)
        self.send_header('Content-Type', mime)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        try: self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError): pass

    # The AList v3 API the Cloud Files page browses: a local fake drive for focus and navigation QA.
    # It says nothing about real drive accounts or whether their lines actually play.
    def do_POST(self):
        path = urlparse(self.path).path
        with lock:
            counts[path] = counts.get(path, 0) + 1
        length = int(self.headers.get('Content-Length', '0'))
        try: body = json.loads(self.rfile.read(length) or b'{}')
        except Exception: body = {}
        if path == '/api/fs/list':
            folder = body.get('path', '/')
            def item(name, is_dir, size=0):
                return {'name': name, 'size': size, 'is_dir': is_dir, 'modified': '2026-11-01T08:00:00Z', 'sign': '', 'thumb': '', 'type': 0}
            if folder == '/':
                items = [item('剧集', True), item('空文件夹', True)] + [item(f'网盘电影 {i:02d}.mp4', False, 1000+i) for i in range(1, 31)] + [item('网盘说明.txt', False, 12)]
            elif folder == '/剧集':
                items = [item(f'剧集 第{i:02d} 集.mp4', False, 2000+i) for i in range(1, 41)]
            elif folder == '/空文件夹':
                items = []
            else:
                return self.send({'code': 404, 'message': 'object not found', 'data': None})
            return self.send({'code': 200, 'message': 'success', 'data': {'content': items, 'total': len(items), 'readme': '', 'header': '', 'write': False, 'provider': 'local'}})
        if path == '/api/fs/get':
            name = body.get('path', '').rsplit('/', 1)[-1]
            return self.send({'code': 200, 'message': 'success', 'data': {'name': name, 'size': 2000, 'is_dir': False, 'modified': '2026-11-01T08:00:00Z', 'sign': '', 'raw_url': base + '/clip.mp4?alist=' + name, 'thumb': '', 'type': 0}})
        return self.send({'code': 404, 'message': 'not found', 'data': None}, 404)

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path
        q = {k:v[0] for k,v in parse_qs(parsed.query).items()}
        with lock:
            counts[path] = counts.get(path, 0) + 1
            count = counts[path]
        if path == '/api/public/settings': return self.send({'code': 200, 'message': 'success', 'data': {'site_title': 'QA 网盘'}})
        if path == '/config.json':
            return self.send({'sites': [
                {'key':'qa-index','name':'片单推荐 / Discover','type':4,'api':base+'/index','indexs':1,'searchable':0},
                {'key':'qa-standard','name':'标准视频 / Movies','type':4,'api':base+'/api'},
                {'key':'qa-slow','name':'慢速加载 / Slow','type':4,'api':base+'/slow'},
                {'key':'qa-empty','name':'空结果 / Empty','type':4,'api':base+'/empty'},
                {'key':'qa-error','name':'失败重试 / Unavailable','type':4,'api':base+'/failure'},
                {'key':'qa-unsupported','name':'不支持的格式 / Unsupported','type':0,'api':base+'/unsupported'},
                {'key':'qa-long','name':'长标题 / Long title','type':4,'api':base+'/api?long=1'},
                {'key':'qa-nocat','name':'无分类 / No categories','type':4,'api':base+'/nocat'}
            ],'lives':[
                {'name':'测试频道 / Channels','url':base+'/live.m3u'},
                {'name':'空播放列表 / Empty','url':base+'/empty.m3u'},
                {'name':'不可用播放列表 / Unavailable','url':base+'/failure.m3u'}
            ]})
        # Python source: a real spider the embedded CPython must run (the name carries the interpreter's version).
        if path == '/py-config.json': return self.send({'sites': [{'key':'qa-py','name':'Python 源 / Python','type':3,'api':base+'/spider.py'}], 'lives': []})
        # Update-feed fixtures: the fork's own feed announces its own release; an empty one announces nothing.
        if path == '/qa-feed-empty.json': return self.send({'releases': []})
        if path == '/qa-feed-new.json': return self.send({'releases': [{'version':'9.9.9','build':999,'date':'2026-11-27','links':{'ios':base,'tvos':base},'features':[{'symbol':'checkmark.shield','title':{'en':'Fixture update','zh-Hans':'夹具更新测试'},'detail':{'en':'QA fixture release from the fork feed.','zh-Hans':'来自分叉自家更新源的质检夹具说明。'}}]}]})
        if path == '/spider.py':
            return self.send("""import sys
sys.path.append('..')
from base.spider import Spider
class Spider(Spider):
    def init(self, extend=''):
        pass
    def getName(self):
        return 'qa-py'
    def homeContent(self, filter):
        return {'class': [{'type_id': 'py', 'type_name': 'Python'}], 'list': []}
    def homeVideoContent(self):
        return {'list': []}
    def categoryContent(self, tid, pg, filter, extend):
        v = '.'.join(str(x) for x in sys.version_info[:3])
        return {'page': 1, 'pagecount': 1, 'list': [{'vod_id': 'py%d' % i, 'vod_name': 'Python %s 运行成功 %02d' % (v, i), 'vod_pic': '', 'vod_remarks': 'py'} for i in range(1, 7)]}
    def searchContent(self, key, quick, pg='1'):
        return {'list': [{'vod_id': 'pys', 'vod_name': key + ' Python搜索成功', 'vod_pic': '', 'vod_remarks': 'py'}]}
    def detailContent(self, ids):
        return {'list': [{'vod_id': ids[0], 'vod_name': 'Python 详情 ' + ids[0], 'vod_play_from': 'py', 'vod_play_url': '第1集$http://127.0.0.1/x'}]}
    def playerContent(self, flag, id, vipFlags):
        return {'parse': 0, 'url': id}
""",mime='text/x-python')
        # Discover candidate cards: one source whose title QA Title One has two files for the same episode, on two lines.
        if path == '/cand-config.json': return self.send({'sites': [{'key':'qa-cand','name':'候选版本 / Versions','type':4,'api':base+'/cand'}], 'lives': []})
        if path == '/cand':
            if 'play' in q: return self.send({'parse':0,'url':base+'/clip.mp4?f='+q['play']})
            files = '第04集 2026.4K.中字.mp4$v4k#第04集 2026.1080p.高码.中字.mp4$v1080'
            if 'ids' in q:
                return self.send({'list':[{'vod_id':'cand1','vod_name':'QA Title One','vod_year':'2023','vod_pic':base+'/poster.png','vod_play_from':'夸克原画#0101$$$夸克智#0101','vod_play_url':files+'$$$'+files}]})
            return self.send({'class':[{'type_id':'movies','type_name':'电影'}],'pagecount':1,'list':[{'vod_id':'cand1','vod_name':'QA Title One','vod_year':'2023','vod_pic':base+'/poster.png'}]})
        # Discover candidate cards shaped like a real title page: nine lines (more than one screen of chips), each with its own
        # number of files for episode 4, so the card row differs from line to line and is rebuilt when the line changes.
        if path == '/ml-config.json': return self.send({'sites': [{'key':'qa-ml','name':'多线路 / Many lines','type':4,'api':base+'/ml'}], 'lives': []})
        if path == '/ml':
            if 'play' in q: return self.send({'parse':0,'url':base+'/clip.mp4?f='+q['play']})
            names = ['夸克原画#0103','夸克智#0103','夸克无限#0103','百度原画#0104','百度原画#0105','百度原画#0106','百度无限#0104','百度智#0105','天翼原画#0106']
            counts_per_line = [2, 4, 1, 4, 4, 3, 2, 4, 1]
            # Every line's versions are labelled differently (quality rotates with the line), so a switched line is
            # visible in the cards' text: quals[(i*3+j) % 5] makes every adjacent line's first card read differently.
            quals = ['1080p', '4K', '720p', '2K', '8K']
            subs = ['高码', '中字', '官方中字', '中英字幕', '国语']
            lines = []
            for i, n in enumerate(counts_per_line):
                lines.append('#'.join('第04集 Other.Mommy.2026.%s.%s.mp4$l%df%d' % (quals[(i*3+j) % 5], subs[(i+j) % 5], i, j) for j in range(n)))
            if 'ids' in q:
                return self.send({'list':[{'vod_id':'ml1','vod_name':'QA Title One','vod_year':'2023','vod_pic':base+'/poster.png','vod_play_from':'$$$'.join(names),'vod_play_url':'$$$'.join(lines)}]})
            return self.send({'class':[{'type_id':'movies','type_name':'电影'}],'pagecount':1,'list':[{'vod_id':'ml1','vod_name':'QA Title One','vod_year':'2023','vod_pic':base+'/poster.png'}]})
        # A drama-length card row: forty episodes on three lines, quality rotating per episode and per line, so a long
        # lazy row can be walked to the last episode and back to the first (the user's "can't reach episode 1" shape).
        if path == '/ml2-config.json': return self.send({'sites': [{'key':'qa-ml2','name':'长剧集 / Long show','type':4,'api':base+'/ml2'}], 'lives': []})
        if path == '/ml2':
            if 'play' in q: return self.send({'parse':0,'url':base+'/clip.mp4?f='+q['play']})
            names2 = ['夸克原画#0107','百度原画#0107','天翼原画#0107']
            quals2 = ['1080p','4K','720p','2K','8K']
            lines2 = []
            for i in range(3):
                lines2.append('#'.join('第%02d集 Long.Show.2026.%s.mp4$m%de%d' % (e+1, quals2[(i*3+e) % 5], i, e) for e in range(40)))
            if 'ids' in q:
                return self.send({'list':[{'vod_id':'ml2','vod_name':'QA Title One','vod_year':'2026','vod_pic':base+'/poster.png','vod_play_from':'$$$'.join(names2),'vod_play_url':'$$$'.join(lines2)}]})
            return self.send({'class':[{'type_id':'tv','type_name':'剧集'}],'pagecount':1,'list':[{'vod_id':'ml2','vod_name':'QA Title One','vod_year':'2026','vod_pic':base+'/poster.png'}]})
        # Cross-source failover: two sources both have QA Title One episode 4; the source the page picks first (the later one
        # in the list, observed in run 46355807845) has a 404 file, the other plays. xs2: the other source answers its play request only after 10 s (too late to matter
        # once the viewer left).
        if path == '/xs-config.json': return self.send({'sites': [{'key':'qa-xsa','name':'跨源甲 / A','type':4,'api':base+'/xsa'},{'key':'qa-xsb','name':'跨源乙 / B','type':4,'api':base+'/xsb'}], 'lives': []})
        if path == '/xs2-config.json': return self.send({'sites': [{'key':'qa-xsa','name':'跨源甲 / A','type':4,'api':base+'/xsa2'},{'key':'qa-xsb','name':'跨源乙 / B','type':4,'api':base+'/xsb'}], 'lives': []})
        if path in ['/xsa','/xsb','/xsa2']:
            if 'play' in q:
                if path == '/xsa2': time.sleep(10)
                return self.send({'parse':0,'url':base+('/missing.mp4' if path == '/xsb' else '/clip.mp4?xs=a')})
            if 'ids' in q:
                return self.send({'list':[{'vod_id':'xs1','vod_name':'QA Title One','vod_year':'2023','vod_pic':base+'/poster.png','vod_play_from':'唯一线路','vod_play_url':'第04集$xs-ep4'}]})
            return self.send({'class':[{'type_id':'movies','type_name':'电影'}],'pagecount':1,'list':[{'vod_id':'xs1','vod_name':'QA Title One','vod_year':'2023','vod_pic':base+'/poster.png'}]})
        # Remote double-click: two lines of three episodes; line one plays clip.mp4, line two slow.mp4. Each play is reported.
        if path == '/rc-config.json': return self.send({'sites': [{'key':'qa-rc','name':'遥控切换 / Remote','type':4,'api':base+'/rc'}], 'lives': []})
        if path == '/rc':
            if 'play' in q:
                reports.append('play ' + q['play'])
                return self.send({'parse':0,'url':base+('/slow.mp4' if q['play'].startswith('l2') else '/clip.mp4')+'?ep='+q['play']})
            # rc3: both lines fast (clip.mp4), so a switched line shows a picture; the ids are f<line>-<episode>.
            if 'ids' in q and q['ids'] == 'rc3':
                return self.send({'list':[{'vod_id':'rc3','vod_name':'遥控测试影片 B','vod_pic':base+'/poster.png','vod_play_from':'线路甲$$$线路乙',
                    'vod_play_url':'#'.join(f'第{i}集$f1-{i}' for i in (1,2,3))+'$$$'+'#'.join(f'第{i}集$f2-{i}' for i in (1,2,3))}]})
            if 'ids' in q and q['ids'] == 'rc2':
                return self.send({'list':[{'vod_id':'rc2','vod_name':'单集影片','vod_pic':base+'/poster.png','vod_play_from':'唯一线路','vod_play_url':'第1集$l1-1'}]})
            if 'ids' in q:
                return self.send({'list':[{'vod_id':q['ids'],'vod_name':'遥控测试影片','vod_pic':base+'/poster.png','vod_play_from':'线路甲$$$线路乙',
                    'vod_play_url':'#'.join(f'第{i}集$l1-{i}' for i in (1,2,3))+'$$$'+'#'.join(f'第{i}集$l2-{i}' for i in (1,2,3))}]})
            return self.send({'class':[{'type_id':'movies','type_name':'电影'}],'pagecount':1,'list':[{'vod_id':'rc1','vod_name':'遥控测试影片','vod_pic':base+'/poster.png'},{'vod_id':'rc2','vod_name':'单集影片','vod_pic':base+'/poster.png'},{'vod_id':'rc3','vod_name':'遥控测试影片 B','vod_pic':base+'/poster.png'}]})
        # Ready-then-dead first line: its playlist loads (the player becomes ready) but the segment 404s, as an
        # expired signed link does; line two plays. The failure must move on, not stop at the error screen.
        if path == '/fo3-config.json': return self.send({'sites': [{'key':'qa-fo3','name':'过期线路 / Stale','type':4,'api':base+'/fo3'}], 'lives': []})
        if path == '/fo3':
            if 'play' in q: return self.send({'parse':0,'url':base+('/stale.m3u8' if q['play'] == 'stale-1' else '/clip.mp4')})
            if 'ids' in q:
                return self.send({'list':[{'vod_id':q['ids'],'vod_name':'过期线路影片','vod_pic':base+'/poster.png',
                    'vod_play_from':'过期线路$$$好线路','vod_play_url':'正片$stale-1$$$正片$episode-1'}]})
            return self.send({'class':[{'type_id':'movies','type_name':'电影'}],'pagecount':1,'list':[{'vod_id':'fo3','vod_name':'过期线路影片','vod_pic':base+'/poster.png'}]})
        # Cross-source chain: the picked source's file 404s; the second source resolves, its playlist loads, but its
        # segment 404s (ready, then dead); only the third plays. The switch must continue past the second source.
        # Every candidate is decisive (same title and year), so the page picks the first site to ANSWER, not the
        # first in the list (run 46942502792 picked qa-xsd and never asked C). C answers at once; B and A stall
        # their search so C always wins. The sites are listed B, A, C so the failover order after C is B then A
        # (SourceFailover.order keeps the viewer's source order).
        if path == '/xs3-config.json': return self.send({'sites': [{'key':'qa-xsd','name':'链乙 / B','type':4,'api':base+'/xsd'},{'key':'qa-xse','name':'链甲 / A','type':4,'api':base+'/xse'},{'key':'qa-xsc','name':'链丙 / C','type':4,'api':base+'/xsc'}], 'lives': []})
        if path in ['/xsc','/xsd','/xse']:
            if 'play' in q:
                return self.send({'parse':0,'url':base+('/missing.mp4' if path == '/xsc' else '/stale.m3u8' if path == '/xsd' else '/clip.mp4')})
            if 'ids' in q:
                return self.send({'list':[{'vod_id':'xs3','vod_name':'QA Title One','vod_year':'2023','vod_pic':base+'/poster.png','vod_play_from':'唯一线路','vod_play_url':'第04集$xs3-ep4'}]})
            if path == '/xsd': time.sleep(1.5)
            if path == '/xse': time.sleep(3)
            return self.send({'class':[{'type_id':'movies','type_name':'电影'}],'pagecount':1,'list':[{'vod_id':'xs3','vod_name':'QA Title One','vod_year':'2023','vod_pic':base+'/poster.png'}]})
        # Same-source line failover: line one's only episode points at a dead address, line two's plays.
        # Answers once, then fails: a refresh that fails must keep the copy the first answer gave.
        if path == '/refresh-once-config.json':
            if count == 1: return self.send({'sites': [{'key':'qa-fo','name':'线路切换 / Lines','type':4,'api':base+'/fo'}], 'lives': []})
            return self.send('Service unavailable',500,'text/plain')
        if path == '/fo-config.json': return self.send({'sites': [{'key':'qa-fo','name':'线路切换 / Lines','type':4,'api':base+'/fo'}], 'lives': []})
        # Line two has two entries of episode 1: the same episode can't be told for sure, so nothing may switch.
        if path == '/fo2-config.json': return self.send({'sites': [{'key':'qa-fo2','name':'线路不明 / Ambiguous','type':4,'api':base+'/fo2'}], 'lives': []})
        if path == '/fo2':
            if 'play' in q: return self.send({'parse':0,'url':base+('/missing.mp4' if q['play'] == 'dead-1' else '/clip.mp4?ambiguous=1')})
            if 'ids' in q:
                return self.send({'list':[{'vod_id':q['ids'],'vod_name':'线路不明影片','vod_pic':base+'/poster.png',
                    'vod_play_from':'坏线路$$$两个第一集','vod_play_url':'第1集$dead-1$$$第1集$episode-1#第1集$episode-2'}]})
            return self.send({'class':[{'type_id':'movies','type_name':'电影'}],'pagecount':1,'list':[{'vod_id':'fo2','vod_name':'线路不明影片','vod_pic':base+'/poster.png'}]})
        if path == '/fo':
            if 'play' in q: return self.send({'parse':0,'url':base+('/missing.mp4' if q['play'] == 'dead-1' else '/clip.mp4')})
            if 'ids' in q:
                return self.send({'list':[{'vod_id':q['ids'],'vod_name':'线路测试影片','vod_pic':base+'/poster.png',
                    'vod_play_from':'坏线路$$$好线路','vod_play_url':'第1集$dead-1$$$第1集$episode-1'}]})
            return self.send({'class':[{'type_id':'movies','type_name':'电影'}],'pagecount':1,'list':[{'vod_id':'fo1','vod_name':'线路测试影片','vod_pic':base+'/poster.png'}]})
        # A Listenify-style music extension: one chart shelf, a search that echoes its text, and a song that plays the QA clip.
        if path == '/qa-report':
            reports.append(q.get('text',''))
            return self.send({'ok':1})
        if path == '/reports': return self.send(reports)
        if path == '/reset-state':
            with lock:
                reports.clear(); counts.clear()
            return self.send({'ok':1})
        if path == '/music-ext.js':
            return self.send("""/*!
 * @name QA Fake FM
 * @description QA fixture extension
 * @version v1
 * @author qa
 */
const appConfig = { ver: 1, name: 'qafm', tabLibrary: { name: '探索', groups: [
  { name: '测试榜单', type: 'playlist', ui: 1, ext: { gid: 'charts' } },
  { name: '测试专辑', type: 'album', ui: 1, ext: { gid: 'albums' } },
  { name: '测试歌手', type: 'artist', ui: 1, ext: { gid: 'artists' } } ] } }
function song(id, name) { return { id: 's' + id, name: name, duration: 180, artist: { id: 'a', name: 'QA Singer' }, ext: { songmid: 'm' + id } } }
async function getConfig() { return jsonify(appConfig) }
async function getPlaylists(ext) {
  const { gid } = argsify(ext)
  if (gid !== 'charts') return jsonify({ list: [] })
  return jsonify({ list: [{ id: 'c1', name: 'Chart One', artist: { name: 'qa' }, ext: { gid: 'chart-songs' } }] })
}
async function getAlbums(ext) {
  const { gid } = argsify(ext)
  if (gid !== 'albums') return jsonify({ list: [] })
  return jsonify({ list: [{ id: 'al1', name: 'QA Album One', artist: { name: 'qa' }, ext: { gid: 'album-songs' } }] })
}
async function getArtists(ext) {
  const { gid } = argsify(ext)
  if (gid !== 'artists') return jsonify({ list: [] })
  return jsonify({ list: [{ id: 'ar1', name: 'QA Artist One', ext: { gid: 'artist-songs' } }] })
}
async function getSongs(ext) {
  const { gid, page } = argsify(ext)
  if (gid === 'chart-songs' && (!page || page <= 1)) return jsonify({ list: [song(1, 'Chart Song One')] })
  if (gid === 'album-songs' && (!page || page <= 1)) return jsonify({ list: [song(2, 'Album Song One')] })
  if (gid === 'artist-songs' && (!page || page <= 1)) return jsonify({ list: [song(3, 'Artist Song One')] })
  return jsonify({ list: [] })
}
async function search(ext) {
  const { text, type } = argsify(ext)
  // Three songs, the first titled exactly as the query, so playing it queues the other two behind it.
  if (type === 'song') return jsonify({ list: [song(7, text), song(8, text + ' B'), song(9, text + ' C')] })
  return jsonify({ list: [] })
}
async function getSongInfo(ext) { return jsonify({ urls: ['BASE/tone.wav'] }) }
""".replace('BASE', base), mime='application/javascript')
        if path == '/empty-config.json': return self.send({'sites': [], 'lives': [{'name':'测试频道','url':base+'/live.m3u'}]})
        # A source whose video details never arrive, for Back while a page is still loading.
        # Also one whose details fail, and one whose video has no episodes, for Back once the page has given up.
        if path == '/stall-config.json': return self.send({'sites': [{'key':'qa-stall','name':'详情卡住 / Stalled','type':4,'api':base+'/stall'},
            {'key':'qa-broken','name':'详情失败 / Broken','type':4,'api':base+'/stall?broken=1'},
            {'key':'qa-no-episodes','name':'没有剧集 / No episodes','type':4,'api':base+'/stall?episodes=0'},
            {'key':'qa-stream-stall','name':'播放卡住 / Stalled stream','type':4,'api':base+'/api?stream=stall'}], 'lives': []})
        if path == '/stall':
            if 'ids' in q and q.get('broken') == '1': return self.send('Service unavailable',503,'text/plain')
            if 'ids' in q and q.get('episodes') == '0': return self.send({'list': [{'vod_id':q['ids'],'vod_name':'测试影片 '+q['ids']}]})
            if 'ids' in q or 'play' in q: time.sleep(120); return self.send({'list': []})
            return self.send({'class':[{'type_id':'movies','type_name':'电影'}],'pagecount':1,
                'list':[{'vod_id':str(i),'vod_name':f'测试影片 {i:02d}','vod_pic':base+'/poster.png','vod_remarks':'更新至 36 集'} for i in range(1,13)]})
        # Downloads: episodes 1 and 2 arrive at once, the rest trickle in, so finished and running downloads show together.
        if path == '/downloads-config.json': return self.send({'sites': [{'key':'qa-downloads','name':'下载 / Downloads','type':4,'api':base+'/api?stream=download'}], 'lives': []})
        # A live stream that never answers, for Back while the player is still loading.
        if path == '/stall.m3u8': time.sleep(120); return self.send('Not found',404,'text/plain')
        if path == '/invalid.json': return self.send('{invalid JSON')
        if path == '/empty.m3u': return self.send('#EXTM3U', mime='audio/x-mpegurl')
        if path == '/failure.m3u': return self.send('Unavailable',503,'text/plain')
        if path == '/live.m3u':
            lines=['#EXTM3U']
            for i in range(1,19):
                group=['新闻','电影','Sports'][i%3]
                lines += [f'#EXTINF:-1 tvg-logo="{base}/poster.png" group-title="{group}",测试频道 {i:02d}',f'{base}/clip.mp4?channel={i}']
            lines += ['#EXTINF:-1 group-title="故障测试",无法播放的频道',base+'/missing.mp4']
            return self.send('\n'.join(lines),mime='audio/x-mpegurl')
        # A long playlist in the user's shape: many groups, each with many channels, so both rail columns scroll.
        if path == '/live-long-config.json': return self.send({'sites': [], 'lives': [{'name':'长列表频道','url':base+'/live-long.m3u'}]})
        if path == '/live-long.m3u':
            lines=['#EXTM3U']
            for g in range(1,21):
                for i in range(1,25):
                    lines += [f'#EXTINF:-1 tvg-logo="{base}/poster.png" group-title="长组{g:02d}",长频道 {g:02d}-{i:02d}',f'{base}/clip.mp4?channel=L{g:02d}-{i:02d}']
            return self.send('\n'.join(lines),mime='audio/x-mpegurl')
        if path == '/inline-config.json':
            return self.send({'sites': [], 'lives': [
                {'group':'内联央视','channels':[{'name':'内联频道一','urls':[base+'/clip.mp4?inline=1a',base+'/clip.mp4?inline=1b']},{'name':'内联频道二','urls':[base+'/clip.mp4?inline=2']},{'name':'无地址频道','urls':[]}]},
                {'name':'内联第二组','channels':[{'name':'内联频道三','url':base+'/clip.mp4?inline=3'}]},
                {'name':'URL型列表','url':base+'/live.m3u'}]})
        if path == '/live.txt':
            rows=[]
            for g,n in [('新闻',3),('电影',3)]:
                rows.append(f'{g},#genre#')
                rows += [f'TXT频道 {g}{i}, {base}/clip.mp4?txt={g}{i}' for i in range(1,n+1)]
            return self.send('\n'.join(rows),mime='text/plain')
        if path == '/poster.png':
            return self.send((root/'Design/yingxia-icon.png').read_bytes(),mime='image/png')
        if path == '/frozen.mp4':
            # The headers and the moov box arrive, then the media data never does: AVPlayer goes readyToPlay and
            # waits for a buffer that never fills, so the player's no-picture timeout can be seen for real.
            media = args.media
            if not media.exists(): return self.send('Generate clip with Scripts/test-player.sh first',404,'text/plain')
            size = media.stat().st_size
            self.send_response(200)
            self.send_header('Content-Type','video/mp4'); self.send_header('Accept-Ranges','bytes')
            self.send_header('Content-Length',str(size))
            self.end_headers()
            try:
                with media.open('rb') as stream:
                    self.wfile.write(stream.read(65536)); self.wfile.flush()
                time.sleep(600)
            except (BrokenPipeError,ConnectionResetError): pass
            return
        # An audio-only stream for the music extension: 20 s of 440 Hz (the fixture song says 0:20), 16-bit mono WAV, with Range support.
        if path == '/tone.wav':
            # 3 minutes of 440 Hz (the fixture song says 3:00): long enough to still be playing when a slow CI snapshot is taken.
            global TONE
            if 'TONE' not in globals():
                rate=8000; frames=rate*180
                data=b''.join(struct.pack('<h',int(8000*math.sin(2*math.pi*440*i/rate))) for i in range(frames))
                TONE=b'RIFF'+struct.pack('<I',36+len(data))+b'WAVEfmt '+struct.pack('<IHHIIHH',16,1,1,rate,rate*2,2,16)+b'data'+struct.pack('<I',len(data))+data
            body=TONE
            size=len(body)
            match=re.match(r'bytes=(\d+)-(\d*)',self.headers.get('Range',''))
            start=int(match[1]) if match else 0
            end=min(int(match[2]) if match and match[2] else size-1,size-1)
            self.send_response(206 if match else 200)
            self.send_header('Content-Type','audio/wav');self.send_header('Accept-Ranges','bytes')
            self.send_header('Content-Length',str(end-start+1))
            if match:self.send_header('Content-Range',f'bytes {start}-{end}/{size}')
            self.end_headers()
            try:self.wfile.write(body[start:end+1])
            except (BrokenPipeError,ConnectionResetError):pass
            return
        if path in ['/clip.mp4','/slow.mp4','/portrait.mp4','/tone.mp4']:
            media = args.media if path in ['/clip.mp4','/slow.mp4'] else args.media.with_name(path.lstrip('/'))
            if not media.exists(): return self.send('Generate clip with Scripts/test-player.sh first',404,'text/plain')
            size=media.stat().st_size
            match=re.match(r'bytes=(\d+)-(\d*)',self.headers.get('Range',''))
            start=int(match[1]) if match else 0
            end=min(int(match[2]) if match and match[2] else size-1,size-1)
            if start>=size:
                self.send_response(416);self.send_header('Content-Range',f'bytes */{size}');self.end_headers();return
            self.send_response(206 if match else 200)
            self.send_header('Content-Type','video/mp4');self.send_header('Accept-Ranges','bytes')
            self.send_header('Content-Length',str(end-start+1))
            if match:self.send_header('Content-Range',f'bytes {start}-{end}/{size}')
            self.end_headers()
            with media.open('rb') as stream:
                stream.seek(start)
                body=stream.read(end-start+1)
                try:
                    if path!='/slow.mp4':self.wfile.write(body)
                    # About 16 KB/s: minutes for the clip.
                    else:
                        for offset in range(0,len(body),4096):self.wfile.write(body[offset:offset+4096]);self.wfile.flush();time.sleep(0.25)
                except (BrokenPipeError,ConnectionResetError):pass
            return
        if path == '/missing.mp4': return self.send('Not found',404,'text/plain')
        if path == '/missing-segment.ts': return self.send('Not found',404,'text/plain')
        # A VOD playlist that loads fine; its one segment is a 404 (an expired signed link's shape).
        if path == '/stale.m3u8':
            body = '#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:2.0,\n' + base + '/missing-segment.ts\n#EXT-X-ENDLIST\n'
            return self.send(body, 200, 'application/vnd.apple.mpegurl')
        if path == '/api/v2/search/anime':
            return self.send({'animes':[{'bangumiId':90001,'animeTitle':'测试影片 1','typeDescription':'QA fixture'}]})
        if path == '/api/v2/bangumi/90001':
            return self.send({'bangumi':{'episodes':[{'episodeId':900010001,'episodeTitle':'第1话'},
                                                   {'episodeId':900010002,'episodeTitle':'第2话'}]}})
        if path == '/api/v2/comment/900010001':
            return self.send({'comments':[{'p':f'{time},1,16777215,qa','m':'Automatic match QA fixture'} for time in [1,30,90]]})
        if path == '/api/v2/comment/900010002':
            return self.send({'comments':[{'p':f'{time},1,16777215,qa','m':'Next episode QA fixture'} for time in [2,20,80]]})
        if path == '/counts': return self.send(counts)
        if path == '/failure': return self.send('Service unavailable',503,'text/plain')
        if path in ['/api','/slow','/empty','/index','/nocat']:
            if path=='/slow':time.sleep(2)
            categories=[{'type_id':'movies','type_name':'电影'},{'type_id':'series','type_name':'电视剧'},{'type_id':'empty','type_name':'空分类'}]
            if path=='/nocat': categories=[]
            # qa-stream-stall: episodes whose stream never answers, so the player opens with episode buttons and no picture.
            if 'play' in q:
                if q['play'] == 'qa-portrait': return self.send({'parse':0,'url':base+'/portrait.mp4'})
                if q['play'] == 'episode-frozen': return self.send({'parse':0,'url':base+'/frozen.mp4'})
                if q['play'] == 'episode-tone': return self.send({'parse':0,'url':base+'/tone.mp4'})
                if q.get('stream')=='download':return self.send({'parse':0,'url':base+('/clip.mp4' if q['play'] in ['episode-1','episode-2'] else '/slow.mp4')})
                return self.send({'parse':0,'url':base+('/stall.m3u8' if q.get('stream')=='stall' else '/clip.mp4')})
            if q.get('ids') == 'qa-playerfix':
                return self.send({'list':[{'vod_id':'qa-playerfix','vod_name':'Player fixtures','vod_pic':base+'/poster.png',
                    'vod_play_from':'Main','vod_play_url':'Frozen$episode-frozen#Tone$episode-tone'}]})
            if q.get('ids', '').startswith('qa-cache-ui-'):
                return self.send({'list':[{'vod_id':q['ids'],'vod_name':'Cached episode fixture',
                    'vod_play_from':'Main','vod_play_url':'Wide$episode-1#Portrait$qa-portrait#Third$episode-3#Fourth$episode-4'}]})
            if q.get('ids')=='drive':
                return self.send({'list':[{'vod_id':'drive','vod_name':'玩具总动员 5','vod_pic':base+'/poster.png','vod_remarks':'4K HDR',
                    'vod_content':'这是一段用于检查详情页布局的简介。 '*24,
                    'vod_play_from':'夸父原1$$$夸父智1$$$嘟嘟无限2','vod_play_url':'$$$'.join(f'[18.35GB] 玩-居-宗 01.mkv$file-{i}' for i in range(3))}]})
            if 'ids' in q:
                return self.send({'list':[{'vod_id':q['ids'],'vod_name':'测试影片 '+q['ids']+(' 蝙蝠侠：骑士陨落 Batman Knightfall Part One 超长标题' if q.get('long') else ''),'vod_pic':base+'/poster.png',
                    'vod_content':'这是一段用于检查详情页布局的简介。 '*24,
                    'vod_play_from':'线路一$$$线路二','vod_play_url':'#'.join(f'第 {i} 集$episode-{i}' for i in range(1,37))+'$$$备用$alternate'}]})
            if path=='/empty' or q.get('t')=='empty' or q.get('wd') in ['没有这个','notfound']:
                return self.send({'class':categories,'list':[],'pagecount':1})
            pg=int(q.get('pg','1'))
            title=q.get('wd') or ('剧集' if q.get('t')=='series' else '测试影片')
            # Searching "few" finds two videos per source and one page: Global Search's results fit in one row.
            few=q.get('wd','').startswith('few')
            if q.get('wd') == 'qa-playerfix':
                return self.send({'class':categories,'list':[{'vod_id':'qa-playerfix','vod_name':'Player fixtures','vod_pic':base+'/poster.png'}],'pagecount':1})
            if q.get('wd') == 'Breaking Bad':
                # Exact-title fixtures, with the quality notes real sources put after a title.
                return self.send({'list':[{'vod_id':'bb%d'%i,'vod_name':n,'vod_pic':base+'/poster.png','vod_remarks':r} for i,(n,r) in enumerate([('Breaking Bad【4K】','4K HDR'),('Breaking Bad','1080P'),('Breaking Bad [国语]','HD'),('Breaking Bad','更新至 62 集')])]})
            videos=[{'vod_id':str((pg-1)*12+i),'vod_name':f'{title} {i:02d}', 'vod_pic':base+'/poster.png','vod_remarks':'更新至 36 集' if i%2 else '1080P'} for i in range(1,3 if few else 13)]
            if path=='/index':
                videos=[{'vod_name':'测试影片','vod_pic':base+'/poster.png','vod_remarks':'7.8'},{'vod_name':'剧集','vod_pic':base+'/poster.png'}]
            # 电影 has TVBox filters (地区, 年份, 排序), for the category filter chips.
            option=lambda names:[{'n':n,'v':'' if n=='全部' else n} for n in names]
            filters={'movies':[{'key':'area','name':'地区','value':option(['全部','中国大陆','中国香港','中国台湾','美国','日本','韩国','泰国','印度','其他'])},
                {'key':'year','name':'年份','value':option(['全部']+[str(y) for y in range(2026,1999,-1)]+['更早'])},
                {'key':'by','name':'排序','value':[{'n':'最新','v':'time'},{'n':'最热','v':'hits'},{'n':'评分','v':'score'}]}]}
            return self.send({'class':categories,'filters':filters,'list':videos,'pagecount':3 if path not in ('/index','/nocat') and not few else 1})
        return self.send('Not found',404,'text/plain')

print(f'QA subscription: {base}/config.json',flush=True)
ThreadingHTTPServer(('127.0.0.1',args.port),Handler).serve_forever()
