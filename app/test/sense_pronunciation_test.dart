import 'package:flutter_test/flutter_test.dart';
import 'package:shici/domain/models.dart';

void main() {
  test('missing plural audio never inherits a singular word recording', () {
    for (final fixture in [
      ('reinforcement', 'uk', '/ˌɹiːɪnˈfɔːsmənt/', '/ˌɹiːɪnˈfɔːsmənts/'),
      ('ream', 'us', '/riːm/', '/riːmz/'),
    ]) {
      final (lemma, accent, singular, plural) = fixture;
      final sense = SenseEntry(
        id: '$lemma-plural',
        pronunciation: {'ipa_$accent': plural, 'audio_$accent': ''},
      );
      final word = WordEntry(
        id: lemma,
        lemma: lemma,
        ipaUs: singular,
        ipaUk: singular,
        audioUs: 'audio/us/$lemma.mp3',
        audioUk: 'audio/uk/$lemma.mp3',
        senses: [sense],
      );
      expect(word.ipaForSense(sense, accent), plural);
      expect(word.audioForSense(sense, accent), isEmpty);
    }
  });

  test('inherited same reading remains playable, while stress differences do not inherit', () {
    final word = WordEntry(
      id: 'upgrade',
      lemma: 'upgrade',
      ipaUs: '/əpˈɡɹeɪd/',
      audioUs: 'audio/us/upgrade-verb.mp3',
      senses: const [],
    );
    expect(word.audioForSense(SenseEntry(id: 'default'), 'us'), word.audioUs);
    expect(
      word.audioForSense(
        SenseEntry(
          id: 'same',
          pronunciation: {'ipa_us': ' /əpˈɡɹeɪd/ ', 'audio_us': ''},
        ),
        'us',
      ),
      word.audioUs,
    );
    expect(
      word.audioForSense(
        SenseEntry(
          id: 'noun',
          pronunciation: {'ipa_us': '/ˈʌp.ɡɹeɪd/', 'audio_us': ''},
        ),
        'us',
      ),
      isEmpty,
    );
    expect(
      word.audioForSense(
        SenseEntry(
          id: 'noun-with-audio',
          pronunciation: {
            'ipa_us': '/ˈʌp.ɡɹeɪd/',
            'audio_us': 'audio/us/upgrade-noun.mp3',
          },
        ),
        'us',
      ),
      'audio/us/upgrade-noun.mp3',
    );
  });
}
