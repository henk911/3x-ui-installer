#!/usr/bin/env python3
"""Provision fresh 3x-ui v3.13+ via its published REST API. No third-party Python packages."""
import argparse
import http.cookiejar
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request


def bail(msg):
    raise SystemExit('ERROR: ' + str(msg))


def api_request(opener, base, path, body=None):
    url = base + path
    data = json.dumps(body, separators=(',', ':')).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method='POST' if data is not None else 'GET', headers={'Content-Type':'application/json'})
    with opener.open(req, timeout=30) as resp:
        obj = json.load(resp)
    if not isinstance(obj, dict) or not obj.get('success'):
        bail(f'API {path}: {obj}')
    return obj.get('obj')


def random_port(used):
    for _ in range(500):
        port = secrets.randbelow(40000) + 20000
        if port in used: continue
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.bind(('0.0.0.0', port))
            used.add(port)
            return port
        except OSError:
            continue
        finally:
            s.close()
    bail('Unable to allocate ports')


def xray_keypair():
    executable = '/usr/local/x-ui/bin/xray-linux-amd64'
    # Xray binaries differ by architecture; search the installed bundle.
    candidates = [os.path.join('/usr/local/x-ui/bin', f) for f in os.listdir('/usr/local/x-ui/bin') if f.startswith('xray') and os.path.isfile(os.path.join('/usr/local/x-ui/bin',f))]
    for binpath in candidates:
        try:
            proc = subprocess.run([binpath, 'x25519'], capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            continue
        if proc.returncode == 0:
            private = re.search(r'PrivateKey:\s*(\S+)|Private key:\s*(\S+)',proc.stdout)
            public = re.search(r'Password:\s*(\S+)|PublicKey:\s*(\S+)|Public key:\s*(\S+)',proc.stdout)
            if private and public:
                return next(x for x in private.groups() if x), next(x for x in public.groups() if x)
    bail('Unable to generate REALITY keypair with bundled Xray')


def inbound(name, port, stream):
    return {'up':0,'down':0,'total':0,'remark':name,'enable':True,'expiryTime':0,'listen':'','port':port,'protocol':'vless',
            'settings':{'clients':[],'decryption':'none'},
            'streamSettings':stream,
            'sniffing':{'enabled':True,'destOverride':['http','tls','quic']}}


def main():
    ap=argparse.ArgumentParser()
    ap.add_argument('--port',type=int,required=True)
    ap.add_argument('--web-path',required=True)
    ap.add_argument('--user',required=True)
    ap.add_argument('--password',default=os.environ.get('XUI_PASSWORD'))
    ap.add_argument('--names',nargs=3,required=True)
    ap.add_argument('--target',default='www.microsoft.com')
    ap.add_argument('--domain',default='')
    ap.add_argument('--cert',default='')
    ap.add_argument('--key',default='')
    ap.add_argument('--server-address',required=True)
    ap.add_argument('--output',default='/root/3xui-setup-results.json')
    args=ap.parse_args()
    if not re.fullmatch(r'[a-zA-Z0-9.-]{1,253}',args.target) or '.' not in args.target: bail('invalid target')
    if not re.fullmatch(r'[a-zA-Z0-9._-]+',args.server_address): bail('invalid server address')
    names=[re.sub(r'[^a-zA-Z0-9_.-]+','-',x.strip()).strip('-') for x in args.names]
    if not all(names) or len(set(names)) != 3: bail('Client names must be distinct and nonempty')
    cookiejar=http.cookiejar.CookieJar()
    opener=urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cookiejar))
    base=f'http://127.0.0.1:{args.port}/{args.web_path.strip("/")}'
    for attempt in range(30):
        try:
            api_request(opener,base,'/login',{'username':args.user,'password':args.password})
            break
        except (urllib.error.URLError,ConnectionError):
            time.sleep(2)
    else: bail('Panel login failed (not available on localhost)')
    old=api_request(opener,base,'/panel/api/inbounds/list')
    if old: bail('Refusing to overwrite an existing deployment: inbounds already present')
    private, public = xray_keypair()
    shortid=secrets.token_hex(8)
    target=args.target
    reality={'show':False,'target':f'{target}:443','xver':0,'serverNames':[target],
             'privateKey':private,'shortIds':[shortid],
             'settings':{'publicKey':public,'fingerprint':'chrome','serverName':target,'spiderX':'/'}}
    used={args.port}
    for cand in (443,8443,2053):
        used.add(cand)
    specs=[]
    # Primary profile: conventional flow; favorable broad client compatibility.
    specs.append(inbound('01-VLESS-REALITY-VISION',443,
        {'network':'tcp','security':'reality','realitySettings':reality,'tcpSettings':{'acceptProxyProtocol':False,'header':{'type':'none'}}}))
    # Independent XHTTP transport, separate REALITY key material to avoid predictable reuse.
    p2,pub2=xray_keypair()
    sid2=secrets.token_hex(8)
    port2=random_port(used)
    specs.append(inbound('02-VLESS-XHTTP-REALITY',port2,
        {'network':'xhttp','security':'reality','realitySettings':{'show':False,'target':f'{target}:443','xver':0,'serverNames':[target],'privateKey':p2,'shortIds':[sid2],
               'settings':{'publicKey':pub2,'fingerprint':'chrome','serverName':target,'spiderX':'/'}},
         'xhttpSettings':{'path':'/'+secrets.token_urlsafe(16),'mode':'stream-one'}}))
    # Real TLS must have real certificate and DNS. Never serve fake TLS.
    if args.domain:
        if not (os.path.isfile(args.cert) and os.path.isfile(args.key)):
            bail('Domain provided but TLS certificate/key files missing')
        specs.append(inbound('03-VLESS-XHTTP-TLS',random_port(used),
            {'network':'xhttp','security':'tls','tlsSettings':{'serverName':args.domain,'certificates':[{'certificateFile':args.cert,'keyFile':args.key}]},
             'xhttpSettings':{'path':'/'+secrets.token_urlsafe(16),'mode':'stream-one'}}))
    # Ensure privileged 443 available before any writes. 443 must not be used by other services.
    check=subprocess.run(['ss','-ltnH','sport = :443'],capture_output=True,text=True,check=True)
    if check.stdout.strip(): bail('Port 443 already in use')
    ids=[]
    records=[]
    for spec in specs:
        # Explicit public share address; admin API is accessed over 127.0.0.1.
        spec['shareAddrStrategy']='custom'
        spec['shareAddr']=args.domain if spec['remark']=='03-VLESS-XHTTP-TLS' else args.server_address
        result=api_request(opener,base,'/panel/api/inbounds/add',spec)
        rows=api_request(opener,base,'/panel/api/inbounds/list')
        matches=[row for row in rows if row.get('remark')==spec['remark']]
        if len(matches)!=1: bail('New inbound not found in panel: '+spec['remark'])
        row=matches[0]
        ids.append(row['id'])
        records.append({'name':spec['remark'],'id':row['id'],'port':row['port'],'network':spec['streamSettings']['network'],'security':spec['streamSettings']['security']})
        print('Created inbound:',spec['remark'],'port',spec['port'],flush=True)
    for name in names:
        # v3.13 can apply Vision only on compatible inbounds; XHTTP remains independent.
        api_request(opener,base,'/panel/api/clients/add',{'client':{'email':name,'flow':'xtls-rprx-vision','enable':True,'totalGB':0,'expiryTime':0,'limitIp':0,'limitHwid':0},'inboundIds':ids})
        print('Created client:',name,flush=True)
    final=api_request(opener,base,'/panel/api/inbounds/list')
    for name in names:
        from urllib.parse import quote
        detail=api_request(opener,base,'/panel/api/clients/get/'+quote(name,safe=''))
        attached=detail.get('inboundIds',[]) if isinstance(detail,dict) else []
        if set(ids) != set(attached):
            bail(f'Client {name} not fully attached: {attached}; expected {ids}')
    output={'server':args.server_address,'clientNames':names,'inbounds':records,'note':'Export each client subscription/QR from 3x-ui. This file contains no private keys.'}
    os.umask(0o077)
    with open(args.output,'w') as f: json.dump(output,f,indent=2)
    os.chmod(args.output,0o600)
    print('ALL DONE. Results:',args.output)


if __name__=='__main__':
    main()
