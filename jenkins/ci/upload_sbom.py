#!/usr/bin/env python3
"""Submit one SBOM; credentials and response tokens never appear in command arguments or logs."""
import json
import os
from pathlib import Path
import sys
import urllib.error
import urllib.parse
import urllib.request
import uuid


def upload(url, project, version, key, bom, opener=None):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme != 'https' or not parsed.hostname or parsed.username or parsed.password or parsed.query or parsed.fragment:
        raise ValueError('服务地址必须为无用户信息、查询参数的 HTTPS URL')
    if not project.strip() or not key or any(c in key for c in '\r\n\0'):
        raise ValueError('缺少有效项目名称或凭据')
    if bom.stat().st_size > 20 * 1024 * 1024:
        raise ValueError('SBOM 超过 20 MiB 限制')
    boundary = 'ci-' + uuid.uuid4().hex
    body = bytearray()
    for name, value in [('autoCreate', 'true'), ('projectName', project), ('projectVersion', version)]:
        body.extend(f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\n\r\n{value}\r\n'.encode())
    body.extend(f'--{boundary}\r\nContent-Disposition: form-data; name="bom"; filename="bom.xml"\r\nContent-Type: application/xml\r\n\r\n'.encode())
    body.extend(bom.read_bytes())
    body.extend(f'\r\n--{boundary}--\r\n'.encode())
    request = urllib.request.Request(url.rstrip('/') + '/api/v1/bom', data=bytes(body), headers={'X-Api-Key': key, 'Content-Type': 'multipart/form-data; boundary=' + boundary}, method='POST')

    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            return None

    transport = opener or urllib.request.build_opener(NoRedirect()).open
    with transport(request, timeout=60) as response:
        raw = response.read(65537)
        if len(raw) > 65536:
            raise ValueError('上传响应超过限制')
        result = json.loads(raw)
        if not isinstance(result, dict) or not isinstance(result.get('token'), str) or not result['token']:
            raise ValueError('上传响应未包含处理令牌')


def main():
    try:
        upload(os.environ.get('CI_DT_URL', ''), os.environ.get('CI_DT_PROJECT', ''), os.environ.get('CI_DT_VERSION', ''), os.environ.get('CI_DT_KEY', ''), Path('target/bom.xml'))
    except (OSError, ValueError, urllib.error.URLError):
        print('SBOM 上传失败：检查地址、凭据、制品及响应状态', file=sys.stderr)
        return 1
    print('SBOM 已提交处理；分析结果需在 Dependency-Track 中核对')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
