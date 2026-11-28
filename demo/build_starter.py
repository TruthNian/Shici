"""Build the full Shici everyday-English starter content package."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import struct
import subprocess
import wave
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

from build_demo import ROOT, VOICE, encode


LESSONS = ROOT / 'starter_lessons.txt'
DEMO = ROOT.parent / 'app' / 'assets' / 'content-package.zip'
TOPICS = [
    '时间与安排', '居家与出门', '沟通与工作', '出行与问路', '购物与用餐', '健康与日常',
]


def read_lessons():
    """Parse the editable list of original senses and review prompts."""
    lessons = []
    identities = set()
    pronunciation = {}
    for number, text in enumerate(LESSONS.read_text(encoding='utf-8').splitlines(), 1):
        if not text or text.startswith('#'):
            continue
        fields = text.split('|')
        if len(fields) != 13 or not all(fields):
            raise ValueError(f'Line {number}: expected 13 nonempty fields')
        (topic, lemma, ipa, sense, pos, en, zh, note,
         collocations, examples, recall, listening, wrong) = fields
        key = f'starter-{lemma}-{sense}'
        if (not re.fullmatch(r'[a-z]+', lemma) or key in identities or
                topic not in TOPICS or pronunciation.setdefault(lemma, ipa) != ipa):
            raise ValueError(f'Line {number}: invalid or inconsistent identity')
        identities.add(key)
        pairs = lambda source: [item.split('~') for item in source.split(';')]
        collocations, examples = pairs(collocations), pairs(examples)
        blank, answer, support = recall.split('~')
        sentence, translation = listening.split('~')
        options = [zh, *wrong.split('~')]
        if (any(len(items) != 2 or any(len(pair) != 2 or not all(pair) for pair in items)
                for items in (collocations, examples)) or
                blank.count('___') != 1 or re.search(rf'\b{re.escape(answer)}\b', blank, re.I) or
                not re.fullmatch(r'[A-Za-z]+', answer) or
                not all(options) or len(options) != 4 or len(set(options)) != 4):
            raise ValueError(f'Line {number}: invalid examples, cloze, or options')
        if sentence in {blank.replace('___', answer), *(pair[0] for pair in examples)}:
            raise ValueError(f'Line {number}: review sentences must differ')
        lessons.append({
            'topic': topic, 'lemma': lemma, 'ipa': ipa,
            'key': key, 'pos': pos, 'definition_en': en, 'definition_zh': zh,
            'note': note, 'collocations': collocations, 'examples': examples,
            'recall': (blank, answer, support), 'listening': (sentence, translation),
            'options': options,
        })
    return sorted(lessons, key=lambda item: (TOPICS.index(item['topic']), item['lemma']))


def voices(model, ffmpeg):
    from piper import PiperVoice, SynthesisConfig

    voice = PiperVoice.load(str(model))
    config = SynthesisConfig(noise_scale=0, noise_w_scale=0)

    def synthesize(text):
        target = io.BytesIO()
        with wave.open(target, 'wb') as output:
            voice.synthesize_wav(text, output, syn_config=config)
        target.seek(0)
        with wave.open(target, 'rb') as recording:
            duration = recording.getnframes() / recording.getframerate()
            pcm = recording.readframes(recording.getnframes())
        if not 0.15 <= duration <= 15 or max(
            abs(value[0]) for value in struct.iter_unpack('<h', pcm)
        ) < 1000:
            raise ValueError(f'Silent or implausible audio for {text!r}')
        # The short lead preserves consonant onsets on players that open a new
        # output stream. Keep the original tail and avoid start-of-word trims.
        result = subprocess.run(
            [str(ffmpeg), '-v', 'error', '-f', 'wav', '-i', 'pipe:0',
             '-af', 'adelay=120', '-c:a', 'libmp3lame', '-b:a', '56k',
             '-map_metadata', '-1', '-write_xing', '0', '-f', 'mp3', 'pipe:1'],
            input=target.getvalue(), capture_output=True, check=True,
        )
        return result.stdout

    return synthesize


def add_lessons(words, files, synthesize):
    authored = {}
    for lesson in read_lessons():
        lemma = lesson['lemma']
        key = lesson['key']
        word = authored.get(lemma)
        if word is None:
            audio = f'audio/us/starter-{lemma}.mp3'
            files[audio] = synthesize(lemma)
            word = authored[lemma] = {
                'id': f'starter-{lemma}', 'lemma': lemma, 'ipa_us': lesson['ipa'],
                'audio_us': audio, 'senses': [], 'modules': {'8': {'usage_notes': []}},
            }
        blank, answer, hint = lesson['recall']
        sentence, translation = lesson['listening']
        sample, sample_zh = lesson['examples'][0]
        audio = f'audio/listening/{key}.mp3'
        files[audio] = synthesize(sentence)
        word['senses'].append({
            'id': key, 'pos': lesson['pos'],
            'definition_en': lesson['definition_en'], 'definition_zh': lesson['definition_zh'],
            'examples': [{'en': en, 'zh': zh} for en, zh in lesson['examples']],
            'collocations_zh': [{'en': en, 'zh': zh} for en, zh in lesson['collocations']],
            'tags': [lesson['topic']],
            'questions': [
                {
                    'id': f'{key}-recall', 'kind': 'recall', 'prompt': blank,
                    'answer': answer, 'support_zh': hint, 'feedback': blank.replace('___', answer),
                },
                {
                    'id': f'{key}-meaning', 'kind': 'meaning',
                    'prompt': f'在 “{sample}” 中，{lemma} 表示什么？',
                    'answer': lesson['definition_zh'], 'choices': lesson['options'],
                    'context': sample, 'feedback': sample_zh,
                },
                {
                    'id': f'{key}-listening', 'kind': 'listening',
                    'prompt': '先听单词，再听句子。', 'answer': lemma,
                    'context': sentence, 'feedback': translation, 'audio': audio,
                    'meaning_answer': lesson['definition_zh'], 'meaning_choices': lesson['options'],
                },
            ],
        })
        word['modules']['8']['usage_notes'].append({
            'sense_id': key, 'note_zh': lesson['note'],
        })
    words.extend(authored.values())


def keep_demo():
    """Include the bundled topics by their original IDs and media paths."""
    with ZipFile(DEMO) as archive:
        words = json.loads(archive.read('words.json'))
        files = {name: archive.read(name) for name in archive.namelist()
                 if name.startswith('audio/')}
    for word in words:
        for sense in word['senses']:
            meanings = next(q['choices'] for q in sense['questions'] if q['kind'] == 'meaning')
            for question in sense['questions']:
                if question['kind'] != 'listening':
                    continue
                # The application checks the isolated word first. Existing
                # listens keep their IDs, context audio and an updated version.
                question.update(
                    version=2, answer=word['lemma'], prompt='先听单词，再听句子。',
                    meaning_answer=sense['definition_zh'], meaning_choices=meanings,
                )
    return words, files


def build(output, model, ffmpeg):
    words, files = keep_demo()
    add_lessons(words, files, voices(model, ffmpeg))
    files['words.json'] = encode(words)
    files['licenses/MIT.txt'] = (ROOT.parent / 'LICENSE').read_bytes()
    files['licenses/ATTRIBUTION.md'] = (
        '# 拾词生活英语入门包\n\n'
        '中文释义、英文释义、用法、例句和练习由拾词开源版编写，采用 MIT 许可证。\n\n'
        f'美式语音由 Piper 使用 [LJ Speech 美音模型]({VOICE}) 合成。'
        '模型库标为 MIT。模型卡标注训练录音为公有领域。语音包中不附带模型与程序。\n'
    ).encode('utf-8')
    manifest = {
        'format': 'shici-content', 'format_version': 2, 'package_type': 'full',
        'package_id': 'shici-open-starter', 'version': 2, 'license': 'MIT',
        'word_count': len(words), 'family_count': len(words),
        'question_count': sum(len(s['questions']) for w in words for s in w['senses']),
        'audio_count': sum(name.startswith('audio/') for name in files),
        'attribution': 'licenses/ATTRIBUTION.md',
        'files': {name: hashlib.sha256(data).hexdigest() for name, data in files.items()},
        'retired_sense_ids': [], 'retired_word_ids': [], 'sense_migrations': {},
    }
    semantic = {k: v for k, v in manifest.items()
                if k not in {'format', 'format_version', 'package_type'}}
    payload = json.dumps(
        {'snapshot_schema': 1, **semantic}, ensure_ascii=False, separators=(',', ':'), sort_keys=True,
    ).encode('utf-8')
    manifest['snapshot_sha256'] = hashlib.sha256(payload).hexdigest()
    files['manifest.json'] = encode(manifest)
    output.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(output, 'w', ZIP_DEFLATED, compresslevel=6) as archive:
        for name, value in sorted(files.items()):
            item = ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
            item.compress_type = ZIP_DEFLATED
            archive.writestr(item, value)
    print(
        f'{output.stat().st_size:,} bytes, {manifest["word_count"]} words, '
        f'{manifest["question_count"]} questions, {manifest["audio_count"]} clips'
    )


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--model', type=Path, required=True)
    parser.add_argument('--ffmpeg', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    options = parser.parse_args()
    build(options.output, options.model, options.ffmpeg)
