
package co.parikshit.otakudub

import java.io.File
import java.io.RandomAccessFile
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.roundToInt

/**
 * Offline timestamp-based dialogue mixer.
 *
 * Input: mono PCM16 WAV clips from VoiceWavWriter.
 * Output: one continuous mono PCM16 WAV.
 *
 * Supports different source sample rates and overlapping
 * dialogue without loading the entire timeline into RAM.
 */
object DialogueAudioMixer {

    private const val OUTPUT_RATE = 24000
    private const val CHUNK_FRAMES = 4096
    private const val WAV_HEADER_SIZE = 44L

    /** A synthesized clip held in memory (a few seconds of 16-bit audio).
     *  The old version did a file seek plus byte reads for every output
     *  sample, which made long videos take hours. */
    private class Source(
        val clip: TimedDialogueClip,
        private val pcm: ShortArray
    ) {
        val sampleCount: Long get() = pcm.size.toLong()

        fun sample(index: Long): Float {
            if (index < 0L || index >= pcm.size) return 0f
            return pcm[index.toInt()] / 32768f
        }

        fun interpolated(position: Double): Float {
            if (position < 0.0 || position >= sampleCount) {
                return 0f
            }

            val first = floor(position).toLong()
            val second = first + 1L
            val fraction = (position - first).toFloat()

            val a = sample(first)
            val b = if (second < sampleCount) {
                sample(second)
            } else {
                a
            }

            return a + (b - a) * fraction
        }
    }

    private fun loadPcm(file: File, segmentId: Int): ShortArray {
        require(file.length() >= WAV_HEADER_SIZE) {
            "Invalid WAV for segment $segmentId."
        }
        val bytes = file.readBytes()
        val count = (bytes.size - WAV_HEADER_SIZE.toInt()) / 2
        require(count > 0) { "Empty WAV for segment $segmentId." }
        val pcm = ShortArray(count)
        var offset = WAV_HEADER_SIZE.toInt()
        for (i in 0 until count) {
            pcm[i] = ((bytes[offset].toInt() and 0xff) or
                (bytes[offset + 1].toInt() shl 8)).toShort()
            offset += 2
        }
        return pcm
    }

    fun mix(
        timeline: DialogueTimeline,
        destination: File
    ): File {

        require(timeline.totalDurationMs > 0L) {
            "Invalid dialogue timeline duration."
        }

        require(timeline.clips.isNotEmpty()) {
            "Dialogue timeline contains no clips."
        }

        val totalFrames = ceil(
            timeline.totalDurationMs.toDouble() *
                OUTPUT_RATE / 1000.0
        ).toLong()

        val dataBytes = totalFrames * 2L

        require(
            totalFrames > 0L &&
                dataBytes <= Int.MAX_VALUE - WAV_HEADER_SIZE
        ) {
            "Dialogue timeline exceeds supported WAV size."
        }

        destination.parentFile?.let { parent ->
            check(parent.isDirectory || parent.mkdirs()) {
                "Cannot create audio output directory."
            }
        }

        val temporary = File(
            destination.absolutePath + ".part"
        )

        val sources = ArrayList<Source>()

        try {
            for (clip in timeline.clips) {
                sources.add(Source(clip, loadPcm(File(clip.wavPath), clip.segmentId)))
            }

            RandomAccessFile(temporary, "rw").use { output ->
                output.setLength(0L)
                writeHeader(output, dataBytes.toInt())

                var frame = 0L

                while (frame < totalFrames) {
                    val count = minOf(
                        CHUNK_FRAMES.toLong(),
                        totalFrames - frame
                    ).toInt()

                    val mixed = FloatArray(count)

                    val chunkStartMs =
                        frame.toDouble() * 1000.0 / OUTPUT_RATE

                    val chunkEndMs =
                        (frame + count).toDouble() *
                            1000.0 / OUTPUT_RATE

                    val active = sources.filter { source ->
                        source.clip.startMs < chunkEndMs &&
                            source.clip.audioEndMs > chunkStartMs
                    }

                    for (source in active) {
                        val clip = source.clip

                        for (i in 0 until count) {
                            val outputTimeMs =
                                (frame + i).toDouble() *
                                    1000.0 / OUTPUT_RATE

                            val relativeMs =
                                outputTimeMs - clip.startMs

                            if (
                                relativeMs < 0.0 ||
                                relativeMs >= clip.audioDurationMs
                            ) {
                                continue
                            }

                            val sourcePosition =
                                relativeMs * clip.sampleRate / 1000.0

                            // Only a clip shortened at the video boundary gets
                            // a short fade, avoiding an audible hard cut.
                            val sourceDurationMs =
                                source.sampleCount.toDouble() * 1000.0 /
                                    clip.sampleRate
                            val truncated = sourceDurationMs >
                                clip.audioDurationMs + 1.0
                            val remainingMs = clip.audioDurationMs - relativeMs
                            val fade = if (truncated) {
                                (remainingMs / 40.0).coerceIn(0.0, 1.0).toFloat()
                            } else {
                                1f
                            }
                            mixed[i] += source.interpolated(
                                sourcePosition
                            ) * fade
                        }
                    }

                    val block = ByteArray(count * 2)
                    for (n in 0 until count) {
                        // Prevent PCM overflow when characters overlap.
                        val pcm = (
                            mixed[n].coerceIn(-1f, 1f) * 32767f
                        ).roundToInt().toShort().toInt()

                        block[n * 2] = (pcm and 0xff).toByte()
                        block[n * 2 + 1] = ((pcm shr 8) and 0xff).toByte()
                    }
                    output.write(block)

                    frame += count
                }

                output.fd.sync()
            }

            if (destination.exists()) {
                check(destination.delete()) {
                    "Cannot replace previous dialogue mix."
                }
            }

            check(temporary.renameTo(destination)) {
                "Cannot finalize dialogue mix."
            }

            return destination

        } finally {
            if (temporary.exists()) {
                temporary.delete()
            }
        }
    }

    private fun writeHeader(
        output: RandomAccessFile,
        dataBytes: Int
    ) {
        fun ascii(value: String) {
            output.write(
                value.toByteArray(Charsets.US_ASCII)
            )
        }

        fun shortLE(value: Int) {
            output.writeByte(value and 0xff)
            output.writeByte((value shr 8) and 0xff)
        }

        fun intLE(value: Int) {
            output.writeByte(value and 0xff)
            output.writeByte((value shr 8) and 0xff)
            output.writeByte((value shr 16) and 0xff)
            output.writeByte((value shr 24) and 0xff)
        }

        ascii("RIFF")
        intLE(36 + dataBytes)
        ascii("WAVE")

        ascii("fmt ")
        intLE(16)

        shortLE(1)
        shortLE(1)

        intLE(OUTPUT_RATE)
        intLE(OUTPUT_RATE * 2)

        shortLE(2)
        shortLE(16)

        ascii("data")
        intLE(dataBytes)
    }
}
