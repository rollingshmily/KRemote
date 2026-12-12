"""Synchronize version strings and render the matching Chinese changelog section."""
import re
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[1]
fields = {
    'koreader/kremote.koplugin/_meta.lua': 'version = "',
    'koreader/kremote.koplugin/kremote_lib/backend.lua': 'Backend.VERSION = "v',
    'src/main.go': 'var Version = "v',
    'src/internal/daemon/daemon.go': 'version = "v',
}
version = r'(?:0|[1-9][0-9]{0,7})(?:\.(?:0|[1-9][0-9]{0,7})){2}'
def read_versions():
    values = {}
    for name, prefix in fields.items():
        matches = re.findall(re.escape(prefix) + '(' + version + ')"', (root/name).read_text())
        if len(matches) != 1:
            raise SystemExit('无法确定版本号 ' + name)
        values[name] = matches[0]
    return values

def notes(v):
    log = (root/'CHANGELOG.md').read_text()
    sections = re.split(r'^## v([^\n]+)\n', log, flags=re.M)
    if len(sections)<3 or sections[1] != v or sections[1::2].count(v)!=1:
        raise SystemExit('请在 CHANGELOG.md 顶部添加唯一的 ## v' + v)
    body = sections[2].strip()
    if not re.search('[一-鿿]', body) or len(body)>480:
        raise SystemExit('请填写不超过 480 字的中文版本说明')
    return body

if __name__ == '__main__':
    versions = read_versions()
    current = next(iter(versions.values()))
    args = sys.argv[1:]
    if len(args)==2 and args[0]=='bump' and re.fullmatch(version,args[1]):
        new = args[1]
        if tuple(map(int,new.split('.'))) <= tuple(map(int,current.split('.'))):
            raise SystemExit('新版本应高于当前版本')
        notes(new)
        for name,prefix in fields.items():
            path=root/name
            path.write_text(path.read_text().replace(prefix+versions[name]+'"',prefix+new+'"'))
        print(new)
    elif len(set(versions.values())) != 1:
        raise SystemExit('各组件版本不一致')
    elif args == ['notes']:
        print(notes(current))
    elif not args:
        print(current)
    else:
        raise SystemExit('release.py [notes | bump X.Y.Z]')
