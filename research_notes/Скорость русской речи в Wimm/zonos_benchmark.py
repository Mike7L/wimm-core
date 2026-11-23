"""Benchmark Wimm's offline MLX server and buffered WAV API on an isolated loopback port."""
import argparse
import array
import csv
import io
import json
import os
import pathlib
import secrets
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
import wave

parser = argparse.ArgumentParser()
parser.add_argument('--export-samples', action='store_true', help='Render both benchmark texts once and save the WAVs.')
parser.add_argument('--sample-voices', nargs='+', metavar='NAME', help='Export the two test phrases for each named catalog voice.')
options = parser.parse_args()
sample_dir = pathlib.Path(__file__).resolve().parent / 'samples'
runtime = pathlib.Path('Apps/WimmStudioWeb/.cache/zonos3').resolve()
models = runtime/'servers/ggml/gguf'
with socket.socket() as probe:
    probe.bind(('127.0.0.1', 0))
    port = probe.getsockname()[1]
token = secrets.token_hex(24)
def api(path, body=None):
    req = urllib.request.Request(f'http://127.0.0.1:{port}/v2/{path}', data=json.dumps(body).encode() if body else None,
                                 headers={'Authorization':'Bearer '+token,'Content-Type':'application/json'})
    with urllib.request.urlopen(req, timeout=60) as response:
        return response.read()

texts = [('short','Да, я слушаю.'),('long','Я сохранила заметку. Вечером мы сможем вернуться к разговору, проверить детали и выбрать следующий шаг.')]
clock = time.monotonic
start = clock()
cmd = [str(runtime/'.venv/bin/python'),'-m','zonos3_mlx',str(models/'backbone-ptq.gguf'),'--host','127.0.0.1','--port',str(port),'--tts-default-voices-dir',str(models/'voices')]
with open('/tmp/wimm-zonos-benchmark-server.log','w') as log:
    server = subprocess.Popen(cmd,cwd=runtime,stdout=log,stderr=log,env={**os.environ,'HF_HUB_OFFLINE':'1','ZONOS3_ACCESS_TOKEN':token})
    try:
        while clock()-start < 60 and server.poll() is None:
            try:
                voices = json.loads(api('speakers'))['speakers']
                break
            except urllib.error.URLError:
                time.sleep(0.1)
        else:
            raise RuntimeError('server did not become ready, see /tmp/wimm-zonos-benchmark-server.log')
        print('startup_ms,'+str((clock()-start)*1000),flush=True)
        voice = voices[0]['id']  # Same first-catalog-voice default as the Wimm angel.
        export = options.export_samples or bool(options.sample_voices)
        requests = [(voice, '', i) for i in range(6)]
        if export:
            catalog = (models / 'voices' / 'README.md').read_text()
            requests = []
            for name in options.sample_voices or ['Ananya']:
                rows = [line for line in catalog.splitlines() if line.startswith(f'| {name} |')]
                if len(rows) != 1:
                    raise ValueError(f'Unknown or ambiguous catalog voice: {name}')
                speaker_id = rows[0].split('`')[1]
                if not any(speaker['id'] == speaker_id for speaker in voices):
                    raise ValueError(f'Unavailable voice: {name}')
                requests.append((speaker_id, name.lower(), 0))
        else:
            print('voice,'+voice,flush=True)
        writer=csv.writer(sys.stdout)
        writer.writerow(['round','text','full_ms','audio_s','peak_pcm16'])
        for voice, name, i in requests:
            for key, phrase in (texts if i or export else texts[:1]):
                begin=clock()
                data=api('generate',{'text':phrase,'language':'ru','speaker_embedding_id':voice,'stream':False,'format':'wav'})
                elapsed=(clock()-begin)*1000
                with wave.open(io.BytesIO(data)) as w:
                    assert w.getsampwidth()==2 and w.getnchannels()==1
                    frames=w.getnframes()
                    seconds=frames/w.getframerate()
                    samples=array.array('h',w.readframes(frames))
                    peak=max(map(abs,samples))
                    assert peak>0
                if export:
                    (sample_dir / f'zonos-{name}-{key}.wav').write_bytes(data)
                writer.writerow([i,key,elapsed,seconds,peak])
                sys.stdout.flush()
    finally:
        if server.poll() is None:
            server.terminate()
            try:
                server.wait(8)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
