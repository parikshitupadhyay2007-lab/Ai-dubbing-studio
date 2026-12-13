package co.parikshit.otakudub

import android.content.Context
import ai.onnxruntime.OrtEnvironment
import java.io.Closeable
import java.io.File
import kotlin.math.abs
import kotlin.math.sqrt

/** Four-stage Supertonic 3 renderer using the upstream Java ONNX graph. */
class SupertonicSpeechSynthesizer(
    context: Context,
    private val models: File
) : Closeable {
    private val env = OrtEnvironment.getEnvironment()
    private val engine: TextToSpeech
    private val styles = HashMap<String, Style>()
    private var closed = false
    init {
        val onnx = File(models, "onnx")
        listOf("duration_predictor.onnx", "text_encoder.onnx", "vector_estimator.onnx",
            "vocoder.onnx", "tts.json", "unicode_indexer.json").forEach {
            require(File(onnx, it).isFile) { "Supertonic component is missing: $it" }
        }
        engine = Helper.loadTextToSpeech(onnx.absolutePath, false, env)
    }
    private fun style(id: String): Style = styles.getOrPut(id) {
        require(Regex("[FM][1-5]").matches(id)) { "Invalid Supertonic voice style" }
        val asset = File(models, "voice_styles/$id.json")
        require(asset.isFile) { "Missing Supertonic voice style $id" }
        Helper.loadVoiceStyle(listOf(asset.absolutePath), false, env)
    }
    fun synthesize(request: VoiceSynthesisRequest, outputDirectory: File): List<SynthesizedDialogueClip> {
        check(!closed)
        require(outputDirectory.isDirectory || outputDirectory.mkdirs())
        val ordered = request.segments.sortedWith(compareBy<NativeDialogueSegment> { it.start }.thenBy { it.id })
        val failures = ArrayList<String>()
        val clips = ordered.mapIndexedNotNull { index, segment ->
            try {
            val voice = request.characterVoices[segment.speakerId]
            require(voice == segment.voiceId) { "Character voice assignment mismatch" }
            require(request.voices.containsKey(voice)) { "Uninstalled character voice" }
            val styleId = when (voice) {
                "en_hero" -> "F1" // Legacy Lessac English heroine profile
                else -> when (voice?.removePrefix("hi_")?.removePrefix("en_")) {
                    "hero" -> "M1"
                    "young_male" -> "M2"
                    "deep_male" -> "M3"
                    "mature_male" -> "M4"
                    "villain", "rough_male" -> "M5"
                    "heroine" -> "F1"
                    "young_female" -> "F2"
                    "mature_female" -> "F3"
                    "strong_female" -> "F4"
                    "youthful_soft", "youthful_bright" -> "F5"
                    else -> error("Supertonic style not assigned for $voice")
                }
            }
            val expressivePrefix = when(segment.delivery) {
                "soft" -> "<breath>"
                "solemn" -> "<sigh>"
                "excited" -> "<laugh>"
                else -> ""
            }
            val nominalWindow = segment.end - segment.start
            // A line may borrow up to 0.8 s of the silence after it, but never
            // runs into the next line (60 ms gap kept). This stops overlapping
            // speech while avoiding unnatural speed-ups.
            val nextStart = ordered.getOrNull(index + 1)?.start
            val borrowLimit = if (nextStart != null) nextStart - 0.06 - segment.start
                else nominalWindow + 0.8
            val window = maxOf(nominalWindow, minOf(nominalWindow + 0.8, borrowLimit))
            require(nominalWindow > 0.0 && segment.text.isNotBlank())
            val text = expressivePrefix + segment.text
            val preset = style(styleId)
            var result = engine.call(text, request.targetLanguage, preset, 8, 1.05f, 0.15f, env)
            // One bounded speed retry; never silently mix speech past the scene boundary.
            // Speech naturalness takes precedence over unlimited forced compression.
            val firstLength = result.duration[0].toDouble()
            if (firstLength.isFinite() && firstLength > window * 1.12 && window >= 0.5) {
                val speed = (1.05 * firstLength / window * 1.03).coerceIn(1.05, 1.28).toFloat()
                if (speed > 1.07f) {
                    val candidate = engine.call(text, request.targetLanguage, preset, 8, speed, 0.15f, env)
                    if (candidate.duration[0].isFinite() &&
                        kotlin.math.abs(candidate.duration[0] - window) <
                        kotlin.math.abs(result.duration[0] - window)) {
                        result = candidate
                    }
                }
            }
            var count = (result.duration[0] * engine.sampleRate).toInt().coerceIn(0, result.wav.size)
            // Last resort for a line that is still too long: speak faster (up to 1.6x),
            // then fade-trim. One overlong line must never abort the whole dub.
            val maxSamples = maxOf(1, (window * 1.12 * engine.sampleRate).toInt())
            if (count > maxSamples && window >= 0.3) {
                val speed = (1.05 * (count.toDouble() / engine.sampleRate) / window * 1.05)
                    .coerceIn(1.05, 1.6).toFloat()
                val fast = engine.call(text, request.targetLanguage, preset, 8, speed, 0.15f, env)
                val fastCount = (fast.duration[0] * engine.sampleRate).toInt().coerceIn(0, fast.wav.size)
                if (fastCount in 1 until count) {
                    result = fast
                    count = fastCount
                }
            }
            require(count > 0) { "Supertonic produced no samples for segment ${segment.id}" }
            val samples = result.wav.copyOf(minOf(count, maxSamples))
            if (samples.size < count) {
                val fadeSamples = (0.03 * engine.sampleRate).toInt().coerceIn(1, samples.size)
                for (k in 0 until fadeSamples) {
                    samples[samples.size - 1 - k] = samples[samples.size - 1 - k] * (k / fadeSamples.toFloat())
                }
            }
            var power = 0.0
            var peak = 0.0
            for (sample in samples) {
                require(sample.isFinite()) { "Non-finite generated audio" }
                val value = abs(sample.toDouble())
                power += value * value
                if (value > peak) peak = value
            }
            require(sqrt(power / samples.size) >= 0.0001 && peak >= 0.001) {
                "Supertonic output is silent for segment ${segment.id}"
            }
            if (peak > 0.98) {
                // Scale loud lines down instead of rejecting them as clipping.
                val gain = (0.98 / peak).toFloat()
                for (i in samples.indices) samples[i] = samples[i] * gain
            }
            val output = VoiceWavWriter.write(File(outputDirectory, "segment_${segment.id}.wav"),
                samples, engine.sampleRate)
            SynthesizedDialogueClip(segment.id, segment.speakerId, segment.voiceId,
                segment.start, segment.end, output.absolutePath, engine.sampleRate)
            } catch (failure: Exception) {
                // One bad line must not discard every other synthesized line.
                failures.add("segment ${segment.id}: ${failure.message}")
                null
            }
        }
        if (clips.isEmpty()) {
            throw IllegalStateException(
                "Speech synthesis failed for every line. First error: ${failures.firstOrNull()}")
        }
        return clips
    }
    override fun close() {
        if (closed) return
        closed = true
        styles.values.forEach { it.close() }
        engine.close()
    }
}
