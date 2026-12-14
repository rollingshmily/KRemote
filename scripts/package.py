"""Package runtime files only. Never bundle a user's data directory."""
import hashlib
import json
import sys
from pathlib import Path
from zipfile import ZipFile, ZIP_DEFLATED

root = Path(__file__).resolve().parents[1]
plugin = root/'koreader/kremote.koplugin'
out = Path(sys.argv[1])
files = [plugin/name for name in ('_meta.lua','main.lua','runtime/kremote_ctl.sh',
                                  'runtime/config.default.json','runtime/bin/kremote',
                                  'kremote_lib/g9n9n.svg','kremote_lib/lan_input.svg')]
files += sorted((plugin/'kremote_lib').glob('*.lua'))
config = json.loads((plugin/'runtime/config.default.json').read_text())
if config['devices'] or any(config['asr'].get(k) for k in ('api_key', 'app_id', 'secret_id', 'upload_url', 'profiles')) or config['ai']['api_key'] or config['ai']['profiles']:
    raise SystemExit('默认配置不能包含个人数据')
with ZipFile(out,'w',ZIP_DEFLATED) as z:
    for path in files:
        if path.is_symlink() or not path.is_file():
            raise SystemExit('无效文件 '+str(path))
        z.write(path,path.relative_to(plugin.parent))
    z.write(root/'LICENSE','kremote.koplugin/LICENSE')
    notice=(root/'COPYRIGHT').read_text()+'\nGo runtime and standard library\n'+Path(sys.argv[2]).read_text()
    notice += '\n' + (root/'docs/THIRD_PARTY.txt').read_text()
    z.writestr('kremote.koplugin/COPYRIGHT.txt',notice)
with ZipFile(out) as z:
    if z.testzip():
        raise SystemExit('压缩包错误')
Path(str(out)+'.sha256').write_text(hashlib.sha256(out.read_bytes()).hexdigest()+'  '+out.name+'\n')
