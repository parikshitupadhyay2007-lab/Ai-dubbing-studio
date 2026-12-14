import '../models/dub_project.dart';
import 'voice_catalog.dart';

/// Outcome of casting. One style is one audible voice, so this report tells
/// which characters share a voice when the language has too few styles.
class VoiceCastReport {
  final Map<String, String> assignments;
  final Map<String, List<String>> voiceToSpeakers;

  const VoiceCastReport(this.assignments, this.voiceToSpeakers);

  int get speakerCount => assignments.length;

  int get distinctVoices => voiceToSpeakers.length;

  /// Characters that must share one voice, as "voice: speaker, speaker".
  /// Empty when every character has its own voice.
  List<String> get sharedVoices => [
        for (final entry in voiceToSpeakers.entries)
          if (entry.value.length > 1) '${entry.key}: ${entry.value.join(', ')}',
      ];

  bool get everyCharacterHasOwnVoice => sharedVoices.isEmpty;
}

class CharacterVoiceCaster {
  const CharacterVoiceCaster();

  /// Cast one voice per character.
  ///
  /// Order of choice, per character:
  /// 1. A preferred role voice that no other character uses.
  /// 2. Any unused voice, even with a role that does not match.
  /// 3. Only when every voice is taken: the least-used voice, chosen in
  ///    catalog order so a resume gives the same result.
  ///
  /// Saved assignments stay, so a user choice is never overwritten.
  VoiceCastReport assign(
    DubProject project, {
    Map<String, VoiceRole> preferredRoles = const {},
  }) {
    // One style represents one independent voice. Piper installation state
    // must never decide whether a bundled Supertonic preset can be cast.
    final distinct = _distinctVoices(project.targetLanguage);

    if (distinct.isEmpty) {
      throw StateError(
        'No bundled Supertonic styles are available for '
        '${project.targetLanguage}.',
      );
    }

    // First-appearance order keeps casting stable across runs.
    final speakers = <String>[];
    for (final segment in project.segments) {
      final speaker = segment.speakerId.trim();
      if (speaker.isEmpty || speaker == 'unknown') continue;
      if (!speakers.contains(speaker)) speakers.add(speaker);
    }

    final validIds = distinct.map((voice) => voice.id).toSet();

    project.characterVoices.removeWhere(
      (speaker, voice) =>
          !speakers.contains(speaker) ||
          !validIds.contains(voice) ||
          (preferredRoles.containsKey(speaker) &&
              VoiceCatalog.byId(voice).role != preferredRoles[speaker]),
    );

    // Count how many characters hold each style. Saved choices count too.
    final usage = <String, int>{};
    for (final voice in project.characterVoices.values) {
      final style = VoiceCatalog.supertonicStyle(voice);
      if (style == null) continue;
      usage[style] = (usage[style] ?? 0) + 1;
    }

    final unused = distinct
        .where((voice) => !usage.containsKey(
              VoiceCatalog.supertonicStyle(voice.id),
            ))
        .toList();

    final unassigned = speakers
        .where((speaker) => !project.characterVoices.containsKey(speaker))
        .toList();

    void take(String speaker, String voiceId) {
      project.characterVoices[speaker] = voiceId;
      final style = VoiceCatalog.supertonicStyle(voiceId)!;
      usage[style] = (usage[style] ?? 0) + 1;
    }

    // Pass 1: honour the requested role when a free voice matches it.
    for (final speaker in [...unassigned]) {
      final role = preferredRoles[speaker];
      if (role == null) continue;
      final index = unused.indexWhere((voice) => voice.role == role);
      if (index < 0) continue;
      take(speaker, unused.removeAt(index).id);
      unassigned.remove(speaker);
    }

    // Acoustic clustering does not establish gender, age, or character role.
    // Unclassified voices are provisional style choices, not predictions, so
    // a different voice is better than a repeated voice for a known role.
    // Pass 2: any free voice.
    for (final speaker in [...unassigned]) {
      if (unused.isEmpty) break;
      take(speaker, unused.removeAt(0).id);
      unassigned.remove(speaker);
    }

    // Pass 3: every style is used. Share the least-used style, in catalog
    // order, and report it. This only happens when the cast is larger than
    // the number of bundled styles.
    for (final speaker in unassigned) {
      VoiceProfile? least;
      var leastCount = 1 << 30;
      for (final voice in distinct) {
        final count =
            usage[VoiceCatalog.supertonicStyle(voice.id)] ?? 0;
        if (count < leastCount) {
          least = voice;
          leastCount = count;
        }
      }
      take(speaker, least!.id);
    }

    for (final segment in project.segments) {
      segment.voiceId = project.characterVoices[segment.speakerId] ?? '';
    }

    final voiceToSpeakers = <String, List<String>>{};
    for (final speaker in speakers) {
      final voice = project.characterVoices[speaker];
      if (voice == null) continue;
      voiceToSpeakers.putIfAbsent(voice, () => <String>[]).add(speaker);
    }

    return VoiceCastReport(
      Map<String, String>.unmodifiable(project.characterVoices),
      Map<String, List<String>>.unmodifiable(
        voiceToSpeakers.map(
          (voice, group) => MapEntry(voice, List<String>.unmodifiable(group)),
        ),
      ),
    );
  }

  /// Keep one profile per Supertonic style so two characters cannot receive
  /// two profile IDs that sound the same.
  List<VoiceProfile> _distinctVoices(String language) {
    final seenStyles = <String>{};
    return VoiceCatalog.available(language).where((profile) {
      final style = VoiceCatalog.supertonicStyle(profile.id);
      return style != null && seenStyles.add(style);
    }).toList(growable: false);
  }
}
