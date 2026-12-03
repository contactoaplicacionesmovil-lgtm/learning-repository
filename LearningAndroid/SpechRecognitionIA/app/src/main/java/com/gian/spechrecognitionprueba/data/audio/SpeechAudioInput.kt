package com.gian.spechrecognitionprueba.data.audio

import com.google.mlkit.genai.common.audio.AudioSource
import kotlinx.coroutines.CoroutineScope
import java.io.Closeable

interface SpeechAudioInput : Closeable {
    suspend fun open(scope: CoroutineScope): AudioSource
    fun stop() {}
    override fun close() {}
}

class DeviceMicAudioInput : SpeechAudioInput {
    override suspend fun open(scope: CoroutineScope): AudioSource = AudioSource.fromMic()
}
