#!/usr/bin/env python3
"""Send one credential-bound notification without logging its URL or payload."""
import argparse
import base64
import hashlib
import hmac
import json
import os
from pathlib import Path
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


def signature(secret, timestamp):
    return base64.b64encode(hmac.new(f'{timestamp}\n{secret}'.encode(), b'', hashlib.sha256).digest()).decode()


def send(url, text, secret='', timeout=15, opener=None):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme != 'https' or not parsed.hostname or parsed.username or parsed.password:
        raise ValueError('Webhook 必须为无用户信息的 HTTPS URL')
    payload = {'msg_type': 'text', 'content': {'text': text}}
    if secret:
        timestamp = str(int(time.time()))
        payload.update(timestamp=timestamp, sign=signature(secret, timestamp))
    request = urllib.request.Request(url, data=json.dumps(payload, ensure_ascii=False).encode(), headers={'Content-Type': 'application/json'}, method='POST')
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            return None
    transport = opener or urllib.request.build_opener(NoRedirect()).open
    with transport(request, timeout=timeout) as response:
        body = response.read(65537)
        if len(body) > 65536:
            raise ValueError('通知响应超过限制')
        result = json.loads(body)
        if not isinstance(result, dict) or type(result.get('code', result.get('StatusCode'))) is not int or result.get('code', result.get('StatusCode')) != 0:
            raise ValueError('通知服务返回失败状态')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--text-file', required=True)
    args = parser.parse_args()
    try:
        send(os.environ.get('CI_FEISHU_WEBHOOK', ''), Path(args.text_file).read_text(), os.environ.get('CI_FEISHU_SECRET', ''))
    except (ValueError, OSError, urllib.error.URLError):
        print('飞书通知失败：检查连接、凭据和响应状态；凭据及响应内容未输出', file=sys.stderr)
        return 1
    print('飞书通知已确认成功')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
