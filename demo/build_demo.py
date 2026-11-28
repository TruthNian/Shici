"""Build the original demonstration vocabulary ZIP."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import wave
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parent
VOICE = 'https://huggingface.co/rhasspy/piper-voices/tree/main/en/en_US/ljspeech/medium'

def encode(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2).encode()

def build(model):
    from piper import PiperVoice
    voice = PiperVoice.load(str(model))
    seeds = json.loads((ROOT / 'lesson_samples.json').read_text(encoding='utf-8'))
    files, words = {}, []

    def audio(path, text):
        buffer = io.BytesIO()
        with wave.open(buffer, 'wb') as target:
            voice.synthesize_wav(text, target)
        files[path] = buffer.getvalue()
        return path

    for entry in seeds:
        english, chinese = entry['definition']
        lemma = entry['word']
        key = 'demo-' + lemma
        sense_id = key + '-common'
        questions = []
        for i, (blank, sentence, translation) in enumerate(entry['recall'], 1):
            questions.append({
                'id': f'{key}-recall-{i}', 'kind': 'recall', 'prompt': blank,
                'context': sentence, 'answer': lemma, 'support_zh': translation,
            })
        for i, (sentence, translation) in enumerate(entry['examples'], 1):
            questions.append({
                'id': f'{key}-meaning-{i}', 'kind': 'meaning',
                'prompt': f'在句子 “{sentence}” 中，{lemma} 表示什么？',
                'answer': chinese, 'choices': [chinese, *entry['distractors']],
                'context': sentence, 'feedback': translation,
            })
        for i, (sentence, translation) in enumerate(entry['listening'], 1):
            questions.append({
                'id': f'{key}-listening-{i}', 'kind': 'listening', 'prompt': '听写整句。',
                'answer': sentence, 'context': sentence, 'feedback': translation,
                'audio': audio(f'audio/listening/{lemma}-{i}.wav', sentence),
                'ignore_terminal_punctuation': True,
            })
        words.append({
            'id': key, 'lemma': lemma, 'ipa_us': entry['ipa'], 'audio_us': audio(f'audio/us/{lemma}.wav', lemma),
            'senses': [{
                'id': sense_id, 'pos': entry['pos'], 'definition_en': english, 'definition_zh': chinese,
                'examples': [{'en': en, 'zh': zh} for en, zh in entry['examples']],
                'collocations_zh': [{'en': en, 'zh': zh} for en, zh in entry['collocations']],
                'questions': questions,
            }],
        })

    files['words.json'] = encode(words)
    files['licenses/ATTRIBUTION.md'] = (
        '# 示例内容\n\n'
        '释义、例句和题目为拾词开源版原创示例，采用 MIT 许可证。'
        f'听力与词音由 Piper 使用 [LJ Speech 美音模型]({VOICE}) 合成。\n'
    ).encode()
    hashes = {name: hashlib.sha256(value).hexdigest() for name, value in sorted(files.items())}
    identity = hashlib.sha256(encode(hashes)).hexdigest()
    files['manifest.json'] = encode({
        'format': 'shici-content', 'format_version': 2, 'package_type': 'full',
        'package_id': 'shici-open-demo', 'version': 1, 'license': 'MIT',
        'snapshot_sha256': identity, 'word_count': len(words), 'family_count': len(words),
        'question_count': sum(len(sense['questions']) for word in words for sense in word['senses']),
        'audio_count': sum(name.endswith('.wav') for name in files), 'files': hashes,
    })
    assets = ROOT.parent / 'app' / 'assets'
    assets.mkdir(exist_ok=True)
    bundle = assets / 'content-package.zip'
    with ZipFile(bundle, 'w', ZIP_DEFLATED, compresslevel=6) as archive:
        for name, value in sorted(files.items()):
            item = ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
            item.compress_type = ZIP_DEFLATED
            archive.writestr(item, value)
    (assets / 'release.json').write_bytes(encode({
        'app_version': '1.0.71', 'bundled_content_version': f'1-{identity[:16]}',
        'bundled_content_sha256': hashlib.sha256(bundle.read_bytes()).hexdigest(),
    }) + b'\n')

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--model', type=Path, required=True)
    build(parser.parse_args().model)
