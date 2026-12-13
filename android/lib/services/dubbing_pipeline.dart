import 'dart:io';
import 'dart:convert';

import '../models/dub_project.dart';
import 'package:flutter/services.dart';

import 'character_voice_caster.dart';
import 'dialogue_quality_gate.dart';
import 'duration_budget.dart';
import 'offline_engine.dart';
import 'otakumind_director.dart';
import 'anime_scene_matcher.dart';
import 'project_repository.dart';
import 'separation_installation.dart';
import 'segment_quality_control.dart';
import 'voice_catalog.dart';

typedef ProgressCallback = void Function(ProjectStage stage);

class DubbingPipeline {
  final OfflineEngine engine;
  final ProjectRepository repository;

  final CharacterVoiceCaster _caster =
      const CharacterVoiceCaster();

  DubbingPipeline(this.engine, this.repository);

  OtakuMindDirector get director => OtakuMindDirector(engine);

  Future<void> _stage(
    DubProject project,
    ProjectStage stage,
    ProgressCallback? progress,
  ) async {
    project.stage = stage;
    await repository.save(project);
    progress?.call(stage);
  }

  List<DubSegment> _parseSegments(dynamic value) {
    if (value is! List) {
      throw OfflineEngineException(
        'Native engine returned an invalid segment list.',
      );
    }

    return [
      for (final item in value)
        DubSegment.fromJson(
          Map<String, dynamic>.from(item as Map),
        ),
    ];
  }

  /// When true, lines whose speaker could not be identified are given the
  /// nearest identified speaker (previous line first) so the dub can finish.
  /// Set to false to require manual voice assignment for every unknown line.
  static const bool autoResolveUnknownSpeakers = true;

  bool _isUnknown(DubSegment s) =>
      s.speakerId.trim().isEmpty || s.speakerId == 'unknown';

  void _resolveUnknownSpeakers(DubProject project) {
    final ordered = List<DubSegment>.from(project.segments)
      ..sort((a, b) => a.start.compareTo(b.start));
    String? last;
    for (final s in ordered) {
      if (_isUnknown(s)) {
        if (last != null) {
          s.speakerId = last;
          s.speakerConfidence = 0.05;
        }
      } else {
        last = s.speakerId;
      }
    }
    // Leading unknown lines take the first identified speaker; if nobody was
    // identified at all, everything becomes a single speaker.
    final firstKnown = ordered.where((s) => !_isUnknown(s)).toList();
    final fallback = firstKnown.isEmpty ? 'speaker_1' : firstKnown.first.speakerId;
    for (final s in ordered) {
      if (_isUnknown(s)) {
        s.speakerId = fallback;
        s.speakerConfidence = 0.05;
      }
    }
  }

  Future<void> _assignCharacterVoices(
    DubProject project,
  ) async {
    if (autoResolveUnknownSpeakers) _resolveUnknownSpeakers(project);
    final available = VoiceCatalog.available(project.targetLanguage);
    if (available.isEmpty) {
      throw OfflineEngineException(
        'No bundled Supertonic voices support ${project.targetLanguage}.',
      );
    }

    final unresolved = project.segments.where((s) =>
        s.speakerId.trim().isEmpty || s.speakerId == 'unknown').toList();
    if (unresolved.isNotEmpty) {
      final preview = unresolved.take(8).map((s) =>
          '#${s.id} (${(s.end - s.start).toStringAsFixed(2)}s)').join(', ');
      throw OfflineEngineException(
        'ECAPA could not establish an acoustic identity for '
        '${unresolved.length} of ${project.segments.length} lines: $preview. '
        'The transcript and successful speaker matches are saved. '
        'Review only these lines in Assign Character Voices; Resume will '
        'preserve confirmed assignments. An anime scene match alone cannot '
        'safely identify an audible speaker.',
      );
    }

    _caster.assign(project);

    for (final segment in project.segments) {
      if (segment.speakerId.trim().isEmpty ||
          segment.speakerId == 'unknown') {
        throw OfflineEngineException(
          'Speaker identification is incomplete for '
          'segment ${segment.id}.',
        );
      }

      if (segment.voiceId.isEmpty) {
        throw OfflineEngineException(
          'No character voice was assigned to '
          'segment ${segment.id}.',
        );
      }

      if (VoiceCatalog.supertonicStyle(segment.voiceId) == null) {
        throw OfflineEngineException(
          'The assigned Supertonic style is unavailable for segment ${segment.id}.',
        );
      }
    }

    await repository.save(project);
  }

  Future<DubProject> process(
    DubProject project, {
    ProgressCallback? onProgress,
  }) async {
    try {
      project.error = null;
      project.outputPath = null;
      // Non-fatal problems collected during the run and shown with the result.
      final notes = <String>[];

      // Validate source before loading large models or resuming checkpoints.
      // A picker cache file may disappear after Android reclaims storage.
      final source = File(project.sourcePath);
      if (!await source.exists() || await source.length() == 0) {
        throw OfflineEngineException(
          'Source media is missing or empty. Re-import the video before resuming.',
        );
      }
      await engine.verifyRuntime();

      // Fail before expensive inference if soundtrack preservation is unavailable.
      // Background-music preservation is a bonus, not a requirement: if the
      // separation model is missing or fails, export with dialogue only and
      // say so, instead of blocking every dub.
      SeparationInstallation? separation;
      String? separationWarning;
      try {
        separation = await SeparationInstallation.load();
      } catch (error) {
        separationWarning =
            'Exported without original background music (separation model unavailable): $error';
      }

      // Existing v5 projects may have reached translation before Android killed
      // the process. Reuse only checkpoints whose data validates.
      final hasTranscript = project.segments.isNotEmpty &&
          project.segments.every((s) => s.original.trim().isNotEmpty &&
              s.start.isFinite && s.end.isFinite && s.end > s.start);
      final hasCasting = hasTranscript && project.characterVoices.isNotEmpty &&
          project.segments.every((s) => s.speakerId.isNotEmpty &&
              s.speakerId != 'unknown' && s.voiceId.isNotEmpty &&
              project.characterVoices[s.speakerId] == s.voiceId);
      if (!hasTranscript) {
        await _stage(project, ProjectStage.transcribing, onProgress);
        final transcript = await engine.transcribe(project);
        final detectedLanguage = (transcript['language'] as String? ?? '')
            .trim().toLowerCase().split(RegExp('[-_]')).first;
        if (detectedLanguage.isEmpty || detectedLanguage == 'auto' ||
            detectedLanguage == 'unknown') {
          throw OfflineEngineException(
            'Whisper could not identify the source language reliably. '
            'Translation cannot proceed with an unknown language.',
          );
        }
        project.sourceLanguage = detectedLanguage;
      final transcribedSegments = _parseSegments(transcript['segments']);
      if (transcribedSegments.map((s) => s.id).toSet().length !=
              transcribedSegments.length ||
          transcribedSegments.any((s) =>
              !s.start.isFinite || !s.end.isFinite ||
              s.start < 0 || s.end <= s.start || s.original.trim().isEmpty)) {
        throw OfflineEngineException('Transcription returned invalid dialogue segments.');
      }
      project.segments
        ..clear()
        ..addAll(transcribedSegments);

      if (project.segments.isEmpty) {
        throw OfflineEngineException(
          'No dialogue was detected in the selected media.',
        );
      }

        await repository.save(project); // transcription checkpoint
      }

      // Resolve franchise/episode context only from a corroborated, explicitly
      // supplied reference corpus. An empty catalog leaves identity unknown
      // and never blocks acoustic diarization or alters speaker IDs.
      if (project.animeSceneContext == null && project.segments.isNotEmpty) {
        final catalogText = await rootBundle.loadString(
            'assets/anime_scene_catalog.json');
        final entries = jsonDecode(catalogText) as List;
        final references = entries.map((entry) =>
            AnimeSceneReference.fromJson(Map<String, dynamic>.from(entry as Map)))
            .toList();
        // Visual evidence is optional: older/audio-only files and unsupported
        // codecs must still dub, but cannot claim multimodal corroboration.
        List<String> frameHashes = const [];
        if (references.any((reference) => reference.frameHashes.isNotEmpty)) {
          try {
            frameHashes = await engine.sampleSceneFrameHashes(project.sourcePath);
          } catch (_) {
            // No frame evidence: text-only retrieval remains explicitly marked.
          }
        }
        final candidate = director.identifyScene(project, references,
            observedFrameHashes: frameHashes);
        if (candidate != null) {
          project.animeSceneContext!['evidence'] =
              frameHashes.isEmpty ? 'dialogue_only' : 'dialogue_and_visual';
        }
        await repository.save(project);
      }

      if (!hasCasting) {
        await _stage(project, ProjectStage.casting, onProgress);
        // A failed casting attempt already persisted diarization. Reuse it
        // when the user supplies voice assignments; do not re-run clustering
        // and invalidate the selected speaker IDs on resume.
        final hasIdentifiedSpeakers = hasTranscript &&
            project.segments.every((s) =>
                s.speakerId.trim().isNotEmpty && s.speakerId != 'unknown');
        if (!hasIdentifiedSpeakers) {
        final casting = await engine.identifySpeakers(project);
      final beforeCasting = List<DubSegment>.from(project.segments);
      final identifiedSegments = _parseSegments(casting['segments']);
      if (identifiedSegments.map((segment) => segment.id).toSet().length !=
              identifiedSegments.length ||
          identifiedSegments.length != beforeCasting.length ||
          identifiedSegments.asMap().entries.any((entry) {
            final original = beforeCasting[entry.key];
            final identified = entry.value;
            return original.id != identified.id ||
                original.original != identified.original ||
                (original.start - identified.start).abs() > 0.001 ||
                (original.end - identified.end).abs() > 0.001 ||
                !identified.start.isFinite || !identified.end.isFinite ||
                identified.start < 0 || identified.end <= identified.start;
          })) {
        throw OfflineEngineException(
          'Speaker identification changed dialogue timing or identity.',
        );
      }

      project.segments
        ..clear()
        ..addAll(identifiedSegments);

      if (project.segments.isEmpty) {
        throw OfflineEngineException(
          'Speaker identification returned no dialogue.',
        );
      }

        await repository.save(project); // diarization checkpoint
        }
        await _assignCharacterVoices(project); // casting checkpoint
      }

      // Legacy checkpoints may contain the literal request value "auto":
      // older native transcription echoed it instead of detected language.
      // Never infer Japanese from the filename or blindly pass "auto" to MT.
      if (project.sourceLanguage.trim().isEmpty ||
          const {'auto', 'unknown'}.contains(
            project.sourceLanguage.trim().toLowerCase())) {
        throw OfflineEngineException(
          'This project has no detected source language (legacy auto '
          'checkpoint). Re-import the video after installing an engine '
          'that reports Whisper detected language. Existing translations '
          'cannot be validated against an unknown source.',
        );
      }

      // Translate and commit each segment independently. A later malformed
      // response must not discard earlier valid dialogue in the same batch.
      await _stage(project, ProjectStage.translating, onProgress);
      const batchSize = 4; // Only refinement batches; translation is atomic per line.
      // One line the model cannot translate must not fail the whole dub: it is
      // skipped (left silent) and reported. If nothing at all translates, the
      // first error is shown so the real cause is visible.
      final untranslatable = <int>{};
      String? firstTranslationError;
      for (final segment in List<DubSegment>.from(project.segments)) {
        if (DialogueQualityGate.acceptableTranslation(
          segment.translation, segment.original, project.sourceLanguage,
          project.targetLanguage,
        )) continue;
        // The model samples its output, so a second try often succeeds where
        // the first was rejected.
        Object? lastError;
        var translated = false;
        for (var attempt = 0; attempt < 2 && !translated; attempt++) {
          try {
            final candidate = await director.translateLine(project, segment);
            segment.translation = candidate;
            project.refinedSegmentIds.remove(segment.id);
            await repository.save(project); // durable successful-line checkpoint
            translated = true;
          } catch (error) {
            lastError = error;
          }
        }
        if (!translated) {
          untranslatable.add(segment.id);
          firstTranslationError ??= lastError.toString();
        }
      }
      if (untranslatable.isNotEmpty) {
        if (untranslatable.length == project.segments.length) {
          throw OfflineEngineException(
            'No dialogue line could be translated. First error: $firstTranslationError',
          );
        }
        project.segments.removeWhere((s) => untranslatable.contains(s.id));
        notes.add('${untranslatable.length} line(s) could not be translated and were left silent.');
        await repository.save(project);
      }

      // A completed translation checkpoint is persisted before refinement.
      await _stage(project, ProjectStage.refining, onProgress);
      // Refinement is optional for recovery safety: preserve the translated
      // dialogue until a complete validated refinement batch is available.
      for (var offset = 0; offset < project.segments.length; offset += batchSize) {
        final pending = project.segments.skip(offset).take(batchSize)
            .where((segment) => !project.refinedSegmentIds.contains(segment.id)).toList();
        if (pending.isEmpty) continue;
        // Refinement is optional: a model failure must not discard already
        // validated translations or force an entire project to restart.
        // Optional model proposal; invalid or failed output never overwrites
        // previously validated translation or changes acoustic identity.
        Map<int, String> accepted;
        try {
          accepted = await director.refineBatch(project, pending);
        } catch (_) {
          await repository.save(project);
          continue;
        }
        for (final segment in pending) {
          final candidate = accepted[segment.id];
          if (candidate != null) {
            segment.translation = candidate;
            project.refinedSegmentIds.add(segment.id);
          }
        }
        await repository.save(project);
      }

      // Length-fit pass: translations that are too long for their scene would
      // overlap the next line. Ask the model to shorten only those lines,
      // up to two more times. Lines still too long are handled by the
      // synthesizer (gap borrowing and bounded speed-up).
      for (var pass = 0; pass < 2; pass++) {
        final tooLong = project.segments.where((s) => !DurationBudget.fitsWithTolerance(
            s.translation, s.end - s.start, project.targetLanguage)).toList();
        if (tooLong.isEmpty) break;
        for (var offset = 0; offset < tooLong.length; offset += batchSize) {
          final batch = tooLong.skip(offset).take(batchSize).toList();
          for (final segment in batch) {
            project.refinedSegmentIds.remove(segment.id);
          }
          Map<int, String> accepted;
          try {
            accepted = await director.refineBatch(project, batch);
          } catch (_) {
            continue;
          }
          for (final segment in batch) {
            final candidate = accepted[segment.id];
            if (candidate != null) {
              segment.translation = candidate;
              project.refinedSegmentIds.add(segment.id);
            }
          }
          await repository.save(project);
        }
      }

      // Restore the persistent speaker-to-voice mapping.
      for (final segment in project.segments) {
        final assigned = project.characterVoices[
          segment.speakerId
        ];

        if (assigned == null ||
            VoiceCatalog.supertonicStyle(assigned) == null) {
          throw OfflineEngineException(
            'A valid character voice is missing for '
            'segment ${segment.id}.',
          );
        }

        segment.voiceId = assigned;

        if (!DialogueQualityGate.acceptableTranslation(
          segment.translation, segment.original, project.sourceLanguage,
          project.targetLanguage)) {
          throw OfflineEngineException(
            'Translated dialogue is missing or invalid for '
            'segment ${segment.id}.',
          );
        }
      }

      // The language model is no longer needed: free its memory before the
      // voice and mixing stages (phones often run out of RAM otherwise).
      await engine.releaseLanguageModel();

      // Drop individual unusable lines instead of failing the whole dub.
      final unusable = project.segments
          .where((segment) => !SegmentQualityControl.inspect(
                segment: segment,
                sourceLanguage: project.sourceLanguage,
                targetLanguage: project.targetLanguage,
              ).passed)
          .map((segment) => segment.id)
          .toSet();
      if (unusable.isNotEmpty && unusable.length < project.segments.length) {
        project.segments.removeWhere((s) => unusable.contains(s.id));
        notes.add('${unusable.length} line(s) failed quality checks and were left silent.');
        await repository.save(project);
      }

      director.verifyBeforeSynthesis(project);

      // Apply deterministic pre-synthesis quality triage to the actual pipeline.
      // Do not generate an MP4 with unresolved identities, malformed dialogue,
      // invalid timing or missing voice assignments.
      final failures = project.segments
          .map((segment) => SegmentQualityControl.inspect(
                segment: segment,
                sourceLanguage: project.sourceLanguage,
                targetLanguage: project.targetLanguage,
              ))
          .where((report) => !report.passed)
          .toList();
      if (failures.isNotEmpty) {
        final preview = failures.take(5).map((report) =>
            '${report.segmentId}: ${report.issues.map((i) => i.name).join(", ")}').join('; ');
        throw OfflineEngineException(
          'Pre-synthesis quality control rejected ${failures.length} '
          'dialogue segment(s). ${preview}',
        );
      }
      await repository.save(project);

      // STEP 6: Generate individual character voices
      await _stage(
        project,
        ProjectStage.synthesizing,
        onProgress,
      );

      final synthesis = await engine.synthesize(project);

      // Matches the native MainActivity synthesize response.
      final clips = synthesis['clips'];

      if (clips is! List || clips.isEmpty) {
        throw OfflineEngineException(
          'Voice synthesis produced no audio clips.',
        );
      }

      final expectedIds = project.segments.map((segment) => segment.id).toSet();
      final returnedIds = <int>{};
      // Index once: long videos can contain thousands of dialogue segments.
      final segmentsById = {for (final s in project.segments) s.id: s};
      if (segmentsById.length != project.segments.length) {
        throw OfflineEngineException('Project contains duplicate segment IDs.');
      }
      for (final item in clips) {
        if (item is! Map || item['segment_id'] is! int ||
            !returnedIds.add(item['segment_id'] as int)) {
          throw OfflineEngineException('Synthesis returned invalid or duplicate clip IDs.');
        }
        final segment = segmentsById[item['segment_id'] as int];
        if (segment == null) {
          throw OfflineEngineException('Synthesis returned an unknown segment.');
        }
        if (item['speaker_id'] != segment.speakerId ||
            item['voice_id'] != segment.voiceId ||
            item['start'] is! num || item['end'] is! num ||
            ((item['start'] as num).toDouble() - segment.start).abs() > 0.001 ||
            ((item['end'] as num).toDouble() - segment.end).abs() > 0.001) {
          throw OfflineEngineException('Synthesis changed character or timing for segment ${segment.id}.');
        }
      }
      final notVoiced = expectedIds.difference(returnedIds);
      if (notVoiced.isNotEmpty) {
        notes.add('${notVoiced.length} line(s) could not be voiced and were left silent.');
      }

      // STEP 7: Synchronize dialogue and export MP4
      await _stage(
        project,
        ProjectStage.exporting,
        onProgress,
      );

      final mixed = await engine.mixDialogue(
        project,
        clips,
      );

      final wavPath = mixed['wav_path'];

      if (wavPath is! String || wavPath.trim().isEmpty) {
        throw OfflineEngineException(
          'Dialogue mixing did not produce a WAV file.',
        );
      }

      if (!await File(wavPath).exists() || await File(wavPath).length() <= 44) {
        throw OfflineEngineException('Dialogue mixer returned a missing or empty WAV file.');
      }
      String finalMix = wavPath;
      if (separation != null) {
        try {
          final stems = await engine.separateSoundtrack(
            sourcePath: project.sourcePath,
            modelPath: separation.modelPath,
            checkpointSha256: separation.sha256,
            inputName: separation.inputName,
            outputName: separation.outputName,
          );
          final accompaniment = stems['accompaniment_path'];
          if (accompaniment is! String || accompaniment.trim().isEmpty) {
            throw OfflineEngineException('Instrumental separation produced no accompaniment.');
          }
          if (!await File(accompaniment).exists() ||
              await File(accompaniment).length() <= 44) {
            throw OfflineEngineException('Separation returned a missing or empty accompaniment WAV.');
          }
          finalMix = await engine.mixSoundtrack(
            dialogueWavPath: wavPath,
            accompanimentPath: accompaniment,
          );
        } catch (error) {
          finalMix = wavPath;
          separationWarning =
              'Exported without original background music (separation failed): $error';
        }
      }

      final exported = await engine.exportVideo(
        project,
        finalMix,
      );

      final output = exported['output_path'];

      if (output is! String || output.trim().isEmpty) {
        throw OfflineEngineException(
          'The media engine did not return an output file.',
        );
      }

      final exportedFile = File(output);
      if (!await exportedFile.exists() || await exportedFile.length() == 0) {
        throw OfflineEngineException(
          'Export reported success but the output MP4 is missing or empty.',
        );
      }
      project.outputPath = output;
      final finalNotes = <String>[
        if (separationWarning != null) separationWarning,
        ...notes,
      ];
      project.error = finalNotes.isEmpty ? null : finalNotes.join(' ');
      // Preserve the private completed MP4 even if publishing to the gallery fails.
      await repository.save(project);
      try {
        await const MethodChannel('co.parikshit.otakudub/offline_engine')
            .invokeMethod<String>('saveCompletedVideo', {
          'path': output,
          'projectId': project.id,
        });
      } catch (error) {
        // A gallery error must not turn an already exported MP4 into a failed dub.
        project.error = [
          if (project.error != null) project.error,
          'Video exported in Projects, but Movies auto-save failed: $error',
        ].join(' ');
      }

      // STEP 8: Save completed project
      await _stage(
        project,
        ProjectStage.completed,
        onProgress,
      );

      return project;
    } catch (error) {
      // Name the stage that was running so a failure report says where it broke.
      project.error = 'Failed while ${project.stage.name}: $error';
      project.stage = ProjectStage.failed;
      try {
        await repository.save(project);
      } catch (_) {
        // Preserve the original processing error when persistence also fails.
      }
      onProgress?.call(ProjectStage.failed);
      rethrow;
    }
  }
}
