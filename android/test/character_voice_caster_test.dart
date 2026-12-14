import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ai_dubbing_studio/models/dub_project.dart';
import 'package:ai_dubbing_studio/services/character_voice_caster.dart';
import 'package:ai_dubbing_studio/services/voice_catalog.dart';

void main() {
  late Directory directory;
  setUp(() async {
    VoiceCatalog.clearInstalled();
    directory = await Directory.systemTemp.createTemp('otakudub_cast_');
    for (final id in ['hi_hero', 'hi_heroine']) {
      final model = File('${directory.path}/$id.onnx');
      final config = File('${directory.path}/$id.onnx.json');
      await model.writeAsBytes([1, 2, 3]);
      await config.writeAsString(jsonEncode({
        'language': {'code': 'hi_IN'}, 'audio': {'sample_rate': 22050},
        'inference': {'noise_scale': 0.667, 'length_scale': 1, 'noise_w': 0.8},
        'phoneme_id_map': {'a': [1]}, 'num_speakers': 1,
      }));
      await VoiceCatalog.registerInstalled(
        profileId: id, modelId: id, modelPath: model.path,
        configPath: config.path,
      );
    }
  });
  tearDown(() async {
    VoiceCatalog.clearInstalled();
    await directory.delete(recursive: true);
  });

  DubSegment line(int id, String speaker) => DubSegment(
    id: id, start: id.toDouble(), end: id + 0.7,
    original: 'Original line', speakerId: speaker, speakerConfidence: 0.7,
  );

  test('automatic casting is stable for recurring speakers', () {
    final project = DubProject(
      id: 'test', title: 'test', sourcePath: 'source.mp4',
      targetLanguage: 'hi',
      segments: [line(1, 'speaker_1'), line(2, 'speaker_2'),
        line(3, 'speaker_1')],
    );
    const CharacterVoiceCaster().assign(project);
    expect(project.characterVoices.length, 2);
    expect(project.characterVoices.values.toSet().length, 2);
    expect(project.segments[0].voiceId, project.segments[2].voiceId);
    final before = Map<String, String>.from(project.characterVoices);
    const CharacterVoiceCaster().assign(project);
    expect(project.characterVoices, before);
  });

  test('different characters receive distinct synthesis styles when possible', () {
    final project = DubProject(
      id: 'style-test', title: 'test', sourcePath: 'source.mp4',
      targetLanguage: 'hi',
      segments: [for (var i = 1; i <= 5; i++) line(i, 'speaker_$i')],
    );
    const CharacterVoiceCaster().assign(project);
    final styles = project.characterVoices.values
        .map(VoiceCatalog.supertonicStyle).toList();
    expect(styles.toSet().length, 5);
  });

  test('six characters with role requests receive six distinct voices', () {
    final project = DubProject(
      id: 'voice-test', title: 'test', sourcePath: 'source.mp4',
      targetLanguage: 'hi',
      segments: [
        line(1, 'm1'), line(2, 'm2'), line(3, 'm3'),
        line(4, 'm4'), line(5, 'f1'), line(6, 'f2'),
      ],
    );
    final report = const CharacterVoiceCaster().assign(project, preferredRoles: {
      'm1': VoiceRole.male, 'm2': VoiceRole.male,
      'm3': VoiceRole.male, 'm4': VoiceRole.male,
      'f1': VoiceRole.female, 'f2': VoiceRole.female,
    });
    expect(report.speakerCount, 6);
    expect(report.distinctVoices, 6);
    expect(report.everyCharacterHasOwnVoice, isTrue);
    expect(report.sharedVoices, isEmpty);
  });

  test('a cast larger than the style pool reports shared voices', () {
    final project = DubProject(
      id: 'large', title: 'test', sourcePath: 'source.mp4',
      targetLanguage: 'hi',
      segments: [for (var i = 1; i <= 12; i++) line(i, 'speaker_$i')],
    );
    final report = const CharacterVoiceCaster().assign(project, preferredRoles: {
      for (var i = 1; i <= 12; i++) 'speaker_$i': VoiceRole.male,
    });
    expect(report.speakerCount, 12);
    expect(report.distinctVoices, 10);
    expect(report.everyCharacterHasOwnVoice, isFalse);
    expect(report.sharedVoices, isNotEmpty);
    expect(project.segments.every((s) => s.voiceId.isNotEmpty), isTrue);
  });

  test('saved casting is preserved rather than overwritten', () {
    final project = DubProject(
      id: 'test', title: 'test', sourcePath: 'source.mp4',
      targetLanguage: 'hi', segments: [line(1, 'speaker_1')],
      characterVoices: {'speaker_1': 'hi_heroine'},
    );
    const CharacterVoiceCaster().assign(project);
    expect(project.segments.single.voiceId, 'hi_heroine');
  });
}
