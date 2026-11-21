"""Re-use a completed WimmCLI Release build, without mutating the build directory."""
import json
import pathlib
import subprocess
import sys
import tempfile
repo = pathlib.Path.cwd()
source = pathlib.Path(__file__).with_name('supertonic.swift').resolve()
out = pathlib.Path(sys.argv[1]).resolve()
lines = (repo / '.build/release.yaml').read_text().splitlines()
commands = [json.loads(l.strip()[6:]) for l in lines if l.lstrip().startswith('args: [')]
link = next(a for a in commands if '-emit-executable' in a and 'WimmCLI' in a)
compile = next(a for a in commands if '-c' in a and 'WimmInfrastructure' in a)
objects = next(a[1:] for a in link if a.endswith('Objects.LinkFileList'))
with tempfile.TemporaryDirectory() as temp:
    filtered = pathlib.Path(temp) / 'objects'
    filtered.write_text(''.join(l for l in pathlib.Path(objects).read_text().splitlines(True) if '/WimmCLI.build/' not in l))
    link[link.index('@'+objects)] = '@'+str(filtered)
    idx = link.index('-alias')-1
    del link[idx:idx+6]
    link[link.index('WimmCLI')] = 'SpeechBench'
    link[link.index('-o')+1] = str(out)
    link[link.index('-num-threads')+1] = '2'
    i = 0
    while i<len(compile):
        if compile[i] in ('-I','-Xcc'):
            link += compile[i:i+2]
            i += 2
        else:
            i += 1
    subprocess.run(link + ['-module-cache-path',str(pathlib.Path(temp)/'module-cache'),'-parse-as-library','-O',str(source)],check=True)
