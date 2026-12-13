package co.parikshit.otakudub

import java.io.File
import java.io.RandomAccessFile

object OfflineSoundtrackMixer {
    fun mix(dialoguePath: String, accompanimentPath: String, outputPath: String): String {
        val speech = File(dialoguePath)
        val music = File(accompanimentPath)
        require(speech.canonicalPath != music.canonicalPath) {
            "Dialogue and accompaniment must be separate files."
        }
        require(speech.isFile && music.isFile)
        require(speech.length() >= 48L && music.length() >= 48L)
        require(File(outputPath).canonicalPath != speech.canonicalPath &&
            File(outputPath).canonicalPath != music.canonicalPath)
        RandomAccessFile(speech, "r").use { voice ->
            RandomAccessFile(music, "r").use { background ->
                val speechFrames = frames(voice, 1, 24000)
                val musicFrames = frames(background, 2, 44100)
                val total = (speechFrames * 44100L + 12000L) / 24000L
                require(total > 0 && total <= (Int.MAX_VALUE - 44L) / 4L)
                // Separation can drop or add a little audio at the end; missing
                // music is treated as silence, so only reject a large mismatch.
                require(kotlin.math.abs(total - musicFrames) <= 441000L) {
                    "Soundtrack durations differ."
                }
                SeparationWavWriter(outputPath, 44100).use { writer ->
                    var index = 0L
                    val musicBuffer = ByteArray(4096 * 4)
                    while (index < total) {
                        val count = minOf(4096L, total - index).toInt()
                        val musicCount = if (index < musicFrames) {
                            minOf(count.toLong(), musicFrames - index).toInt()
                        } else 0
                        if (musicCount > 0) {
                            background.seek(44L + index * 4L)
                            background.readFully(musicBuffer, 0, musicCount * 4)
                        }
                        // One block read per chunk; the old code seeked and read
                        // single bytes for every sample (minutes of extra work).
                        val firstSpeech = minOf(index * 24000L / 44100L, speechFrames - 1L)
                        val lastSpeech = minOf((index + count - 1) * 24000L / 44100L, speechFrames - 1L)
                        val speechBuffer = ByteArray(((lastSpeech - firstSpeech + 1L) * 2L).toInt())
                        voice.seek(44L + firstSpeech * 2L)
                        voice.readFully(speechBuffer)
                        val left = FloatArray(count)
                        val right = FloatArray(count)
                        for (i in 0 until count) {
                            val position = index + i
                            val ml = if (i < musicCount) pcm16(musicBuffer, i * 4) else 0f
                            val mr = if (i < musicCount) pcm16(musicBuffer, i * 4 + 2) else 0f
                            val speechIndex = minOf(position * 24000L / 44100L, speechFrames - 1L) - firstSpeech
                            val dialogue = pcm16(speechBuffer, (speechIndex * 2L).toInt())
                            left[i] = ml * 0.48f + dialogue * 0.50f
                            right[i] = mr * 0.48f + dialogue * 0.50f
                        }
                        writer.append(left, right)
                        index += count
                    }
                    return writer.finish()
                }
            }
        }
    }

    private fun pcm16(buffer: ByteArray, offset: Int): Float =
        (((buffer[offset].toInt() and 255) or (buffer[offset + 1].toInt() shl 8)).toShort()) / 32768f

    private fun RandomAccessFile.pcm(): Float {
        val lo = readUnsignedByte()
        val hi = readUnsignedByte()
        return (lo or (hi shl 8)).toShort() / 32768f
    }

    private fun frames(file: RandomAccessFile, channels: Int, rate: Int): Long {
        val header = ByteArray(44)
        file.readFully(header)
        fun word(offset: Int) = (header[offset].toInt() and 255) or
            ((header[offset + 1].toInt() and 255) shl 8)
        fun integer(offset: Int): Long = (0..3).fold(0L) { value, i ->
            value or ((header[offset + i].toLong() and 255L) shl (8 * i))
        }
        fun tag(offset: Int) = String(header, offset, 4, Charsets.US_ASCII)
        require(tag(0) == "RIFF" && tag(8) == "WAVE" &&
            tag(12) == "fmt " && tag(36) == "data" &&
            integer(16) == 16L && word(20) == 1 &&
            word(22) == channels && integer(24) == rate.toLong() &&
            word(34) == 16)
        val bytes = integer(40)
        require(integer(28) == rate.toLong() * channels * 2L &&
            word(32) == channels * 2)
        require(bytes > 0 && bytes % (channels * 2) == 0L &&
            bytes <= file.length() - 44L)
        return bytes / (channels * 2)
    }
}
